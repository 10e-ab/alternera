defmodule Alternera.Proxy.Streaming.H1ConnectionNominatedTest do
  # RFC 9110 §7.6.1 through the H1 codec with a pipeline in the way: the
  # fields a client's `Connection` names are the client's lines, removed
  # before the steps run. Removed at the wire, as they were, a nomination
  # also deleted the header a step had written under that name: a client
  # sending `Connection: X-Authenticated-Client` reached the upstream
  # without the identity header the pipeline set.
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.Pipelines
  alias Alternera.Proxy.Streaming.H1PoolForwarder

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp header(name), do: %{"in" => "request_headers", "name" => name}

  # A pipeline whose Set step writes each `{name, value}` on the request.
  defp set_request_headers(tenant, rows) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "identity for the upstream #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      on_receive: [
        %{
          "plugin" => "set",
          "settings" => %{
            "values" => for({name, value} <- rows, do: %{"to" => header(name), "value" => value})
          }
        }
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  # An upstream that hands the test the request it got and answers 200.
  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          send(parent, {:upstream_request, read_head(sock)})

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
          )

          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  defp read_head(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} ->
        acc = acc <> bytes
        if acc =~ "\r\n\r\n", do: acc, else: read_head(sock, acc)

      _ ->
        acc
    end
  end

  # Sends a GET with `lines` through the H1 codec's forward door and
  # returns the header lines the upstream got, `{lower-case name, value}`.
  defp upstream_headers(tenant, lines) do
    upstream_port = start_upstream()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok =
      :gen_tcp.send(
        client,
        "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
          Enum.map_join(lines, &(&1 <> "\r\n")) <> "\r\n"
      )

    assert {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(client, 0, 5_000)
    :gen_tcp.close(client)
    Task.await(task, 5_000)

    assert_receive {:upstream_request, request}, 3_000
    [head, _body] = :binary.split(request, "\r\n\r\n")
    [_request_line | header_lines] = String.split(head, "\r\n")

    for line <- header_lines do
      [name, value] = String.split(line, ":", parts: 2)
      {String.downcase(name), String.trim(value)}
    end
  end

  defp values(headers, name), do: for({^name, value} <- headers, do: value)

  test "a header a step wrote survives the client naming it in Connection", %{tenant: tenant} do
    set_request_headers(tenant, [{"X-Authenticated-Client", "client-7"}])

    headers =
      upstream_headers(tenant, [
        "X-Authenticated-Client: forged",
        "Connection: close, X-Authenticated-Client"
      ])

    # The step's value, once: the client's line left before the step ran.
    assert values(headers, "x-authenticated-client") == ["client-7"]
    assert values(headers, "connection") == []
  end

  # The client's own value equal to the step's: nothing tells the two
  # apart once the step has run, which is why the client's line leaves
  # before it.
  test "also when the client sent the very value the step writes", %{tenant: tenant} do
    set_request_headers(tenant, [{"X-Admin", "false"}])

    headers = upstream_headers(tenant, ["X-Admin: false", "Connection: X-Admin"])

    assert values(headers, "x-admin") == ["false"]
  end

  test "and when the client names it without sending it", %{tenant: tenant} do
    set_request_headers(tenant, [{"Alternera-Client", "token-1"}])

    headers = upstream_headers(tenant, ["Connection: Alternera-Client, keep-alive"])

    assert values(headers, "alternera-client") == ["token-1"]
    assert values(headers, "connection") == []
    assert values(headers, "keep-alive") == []
  end

  test "the client's own nominated fields still never reach the upstream", %{tenant: tenant} do
    set_request_headers(tenant, [{"X-Env", "staging"}])

    headers =
      upstream_headers(tenant, [
        "X-Hop: secret",
        "x-other: 1",
        "Keep-Alive: timeout=5",
        "TE: trailers",
        "X-Keep: yes",
        "Connection: X-Hop, TE",
        "Connection: x-other"
      ])

    assert values(headers, "x-hop") == []
    assert values(headers, "x-other") == []
    assert values(headers, "te") == []
    assert values(headers, "keep-alive") == []
    assert values(headers, "connection") == []
    assert values(headers, "x-keep") == ["yes"]
    assert values(headers, "x-env") == ["staging"]
  end
end
