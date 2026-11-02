defmodule AlterneraProxy.Proxy.Streaming.H1TransformSourceTargetTest do
  # A Transform step with a source and a target (`Plugin.Location`)
  # through the H1 codec: the exchange (`Pipelines.Runner.exchange/1`)
  # travels from the request phase to the response phases, a body step's
  # header writes reach the head that is forwarded, and a variable set on
  # the request is read on the response.
  #
  # async: false — the forwarder runs in a process of its own and reads the
  # tenant's settings from the global cache.
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.SettingsCache

  setup do
    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  defp create_pipeline(tenant, steps) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "source and target #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}],
      on_receive: for({:on_receive, node} <- steps, do: node),
      on_send: for({:on_send, node} <- steps, do: node)
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  # `{section, node}`: the step in the section its side runs in.
  defp transform(direction, source, target, actions \\ []) do
    {section(direction),
     %{
       "plugin" => "transform",
       "settings" => %{"source" => source, "target" => target, "actions" => actions}
     }}
  end

  defp section("request"), do: :on_receive
  defp section("response"), do: :on_send

  defp header(side, name), do: %{"in" => "#{side}_headers", "name" => name}
  defp body(side, path), do: %{"in" => "#{side}_body", "path" => path}
  defp var(name), do: %{"in" => "vars", "name" => name}

  # An upstream that records the request it got and answers `response`.
  defp start_upstream(response) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          send(parent, {:upstream_request, read_request(sock)})
          :gen_tcp.send(sock, response)
          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  defp read_request(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} ->
        acc = acc <> bytes
        if request_complete?(acc), do: acc, else: read_request(sock, acc)

      _ ->
        acc
    end
  end

  defp request_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [head, body] ->
        case Regex.run(~r/content-length:\s*(\d+)/i, head) do
          [_, length] -> byte_size(body) >= String.to_integer(length)
          nil -> true
        end

      _ ->
        false
    end
  end

  # Sends `raw` (with `{upstream}` for the upstream's authority) through the
  # H1 codec. Returns the response head and body the client got.
  defp exchange(tenant, raw, upstream_response) do
    upstream_port = start_upstream(upstream_response)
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

    :ok = :gen_tcp.send(client, String.replace(raw, "{upstream}", "127.0.0.1:#{upstream_port}"))
    response = recv_all(client)
    assert Task.await(task, 5_000) == :ok

    [head, body] = :binary.split(response, "\r\n\r\n")
    if head =~ ~r/\r\ntransfer-encoding: chunked/i, do: {head, dechunk(body)}, else: {head, body}
  end

  # A body the steps left as it was goes back to the client chunked.
  defp dechunk(chunked, acc \\ <<>>) do
    [size, rest] = :binary.split(chunked, "\r\n")

    case String.to_integer(size, 16) do
      0 ->
        acc

      n ->
        <<data::binary-size(^n), "\r\n", rest::binary>> = rest
        dechunk(rest, acc <> data)
    end
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp ok_response(body, extra \\ "", type \\ "application/json") do
    "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n" <>
      extra <> "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
  end

  defp upstream_request do
    assert_receive {:upstream_request, request}, 3_000
    :binary.split(request, "\r\n\r\n") |> List.to_tuple()
  end

  test "a request header into a request body field", %{tenant: tenant} do
    create_pipeline(tenant, [
      transform("request", header("request", "X-User-Id"), body("request", "user.id"))
    ])

    exchange(
      tenant,
      "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nX-User-Id: 42\r\n" <>
        "Content-Type: application/json\r\nContent-Length: 7\r\nConnection: close\r\n\r\n" <>
        ~s({"a":1}),
      ok_response("ok")
    )

    {head, body} = upstream_request()
    assert body == ~s({"a":1,"user":{"id":"42"}})
    assert head =~ ~r/\r\ncontent-length: #{byte_size(body)}/i
  end

  test "a Set step's head and body writes both go upstream", %{tenant: tenant} do
    create_pipeline(tenant, [
      {:on_receive,
       %{
         "plugin" => "set",
         "settings" => %{
           "values" => [
             %{"to" => header("request", "X-Env"), "value" => "staging"},
             %{"to" => body("request", "user.id"), "from" => header("request", "X-User-Id")}
           ]
         }
       }}
    ])

    exchange(
      tenant,
      "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nX-User-Id: 42\r\n" <>
        "Content-Type: application/json\r\nContent-Length: 7\r\nConnection: close\r\n\r\n" <>
        ~s({"a":1}),
      ok_response("ok")
    )

    {head, body} = upstream_request()
    assert body == ~s({"a":1,"user":{"id":"42"}})
    assert head =~ ~r/\r\nx-env: staging/i
  end

  test "a request body field into a request header that goes upstream", %{tenant: tenant} do
    create_pipeline(tenant, [
      transform("request", body("request", "order.id"), header("request", "X-Order"))
    ])

    exchange(
      tenant,
      "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Type: application/json\r\n" <>
        "Content-Length: 18\r\nConnection: close\r\n\r\n" <> ~s({"order":{"id":7}}),
      ok_response("ok")
    )

    {head, body} = upstream_request()
    assert head =~ "\r\nX-Order: 7"
    assert body == ~s({"order":{"id":7}})
  end

  test "a variable set on the request becomes a response header", %{tenant: tenant} do
    create_pipeline(tenant, [
      transform("request", header("request", "X-Trace"), var("trace")),
      transform("response", var("trace"), header("response", "X-Trace-Echo"))
    ])

    {head, "ok"} =
      exchange(
        tenant,
        "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nX-Trace: t-1\r\nConnection: close\r\n\r\n",
        ok_response("ok")
      )

    assert head =~ ~r/\r\nx-trace-echo: t-1/i
  end

  test "a response body field into a response header", %{tenant: tenant} do
    create_pipeline(tenant, [
      transform("response", body("response", "id"), header("response", "X-Id"))
    ])

    {head, body} =
      exchange(
        tenant,
        "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n",
        ok_response(~s({"id":"r-9"}))
      )

    assert head =~ "\r\nX-Id: r-9"
    assert body == ~s({"id":"r-9"})
  end

  test "a response step reads the request body, kept for it", %{tenant: tenant} do
    create_pipeline(tenant, [
      transform("response", body("request", "ref"), header("response", "X-Ref"))
    ])

    {head, _body} =
      exchange(
        tenant,
        "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Type: application/json\r\n" <>
          "Content-Length: 11\r\nConnection: close\r\n\r\n" <> ~s({"ref":"a"}),
        ok_response("ok")
      )

    {_upstream_head, upstream_body} = upstream_request()
    assert upstream_body == ~s({"ref":"a"})
    assert head =~ ~r/\r\nx-ref: a/i
  end
end
