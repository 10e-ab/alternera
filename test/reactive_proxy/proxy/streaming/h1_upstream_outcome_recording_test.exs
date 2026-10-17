defmodule ReactiveProxy.Proxy.Streaming.H1UpstreamOutcomeRecordingTest do
  @moduledoc """
  On the HTTP/1.1 door the exchange row says what happened to the upstream
  (`http_exchanges.upstream`) and whether a pipeline's On error ran
  (`on_error`): the upstream answered, was never called (a Respond or a
  Fail on the request), had its response replaced (a Respond in On send),
  or failed with an On error that ran and did not answer.
  """
  # async: false — the application's recorder writes the rows, reaching the
  # sandbox only in shared mode (`checkout_proxy_repos!/0`).
  use ExUnit.Case, async: false

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.TrafficRepo

  setup do
    ReactiveProxy.TestHelpers.checkout_proxy_repos!()
    %{tenant: ReactiveProxy.TestHelpers.create_tenant()}
  end

  defp pipeline!(tenant, sections) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "upstream outcome",
          host_pattern: "^127\\.0\\.0\\.1.*$",
          enabled: true
        },
        sections
      )
      |> ReactiveProxy.PipelineFactory.to_flow()
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp respond(status),
    do: %{"plugin" => "respond", "settings" => %{"status" => status, "body" => "answered"}}

  defp set_header,
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Seen" => "1"}}]}
    }

  defp start_forwarder(opts) do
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

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)
    {client_sock, task}
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _ -> acc
    end
  end

  defp unused_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  # An upstream that answers every request with 200 "from upstream".
  defp answering_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)

      :ok =
        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\nfrom upstream"
        )

      receive do
        :never -> :ok
      end
    end)

    port
  end

  defp exchange(tenant, port) do
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    :ok =
      :gen_tcp.send(
        client,
        "GET /outcome HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
      )

    response = drain(client)
    Task.shutdown(task, :brutal_kill)
    {response, fetch_row(tenant.id)}
  end

  defp fetch_row(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT status_code, answered_by, upstream, on_error " <>
             "FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[status, answered_by, upstream, on_error]]}} ->
        %{status: status, answered_by: answered_by, upstream: upstream, on_error: on_error}

      _ when attempts > 0 ->
        Process.sleep(30)
        fetch_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  test "an upstream that answers is called", %{tenant: tenant} do
    {response, row} = exchange(tenant, answering_upstream())

    assert response =~ "from upstream"
    assert %{status: 200, upstream: "called", on_error: nil, answered_by: nil} = row
  end

  test "a Respond on the request never calls the upstream", %{tenant: tenant} do
    pipeline!(tenant, %{on_receive: [respond(201)]})
    {response, row} = exchange(tenant, unused_port())

    assert response =~ "HTTP/1.1 201"
    assert %{status: 201, upstream: "not_called", on_error: nil, answered_by: "pipeline"} = row
  end

  test "a Fail nothing answers never calls the upstream either", %{tenant: tenant} do
    fail = %{"plugin" => "fail", "settings" => %{"type" => "blocked", "message" => "no"}}
    pipeline!(tenant, %{on_receive: [fail]})
    {response, row} = exchange(tenant, unused_port())

    assert response =~ "HTTP/1.1 502"
    assert %{status: 502, upstream: "not_called", on_error: nil, answered_by: nil} = row
  end

  test "a Respond in On send replaces the upstream's response", %{tenant: tenant} do
    pipeline!(tenant, %{on_send: [respond(202)]})
    {response, row} = exchange(tenant, answering_upstream())

    assert response =~ "HTTP/1.1 202"
    assert %{status: 202, upstream: "replaced", on_error: nil, answered_by: "pipeline"} = row
  end

  test "an On error that runs on a failed upstream and does not answer", %{tenant: tenant} do
    # A flow defaults to empty (no pivot, the pipeline answers itself), so the
    # pipeline that only adds On error names its Upstream pivot.
    pipeline!(tenant, %{
      flow: [%{"id" => "upstream", "plugin" => "upstream"}],
      on_error: [set_header()]
    })

    {response, row} = exchange(tenant, unused_port())

    assert response =~ "HTTP/1.1 502"
    assert %{status: 502, upstream: "failed", on_error: "ran", answered_by: nil} = row
  end

  test "an On error that answers a failure on the request", %{tenant: tenant} do
    fail = %{"plugin" => "fail", "settings" => %{"type" => "not_found", "status" => 404}}
    pipeline!(tenant, %{on_receive: [fail], on_error: [respond(404)]})
    {response, row} = exchange(tenant, unused_port())

    assert response =~ "HTTP/1.1 404"
    assert %{upstream: "not_called", on_error: "answered", answered_by: "pipeline"} = row
  end
end
