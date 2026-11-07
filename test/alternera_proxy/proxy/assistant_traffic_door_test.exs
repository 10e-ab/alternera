defmodule AlterneraProxy.Proxy.AssistantTrafficDoorTest do
  @moduledoc """
  The assistant's own model call (`AlterneraProxy.AssistantTraffic`) through
  the real forward door: only its internal token says it is one. Such a
  call passes the tenant's pipelines, reaches the upstream without the
  marker, and is recorded with the marker and its key masked. A client that
  sends the marker itself is treated as any other client: its pipelines
  apply and the marker is not recorded.

  async: false — starts the forward listener (its bound port is global) and
  the rows are written by the application's recorder in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.AssistantTraffic
  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.InternalHttpClient
  alias AlterneraProxy.TrafficRepo

  @moduletag timeout: 60_000

  @api_key "sk-test-not-a-real-key-1234567890"

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant(%{body_transformations_enabled: false})
    %{port: _port} = start_forward_proxy!()
    upstream = start_upstream()

    # A pipeline that answers every request to the upstream's host itself.
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "answers everything",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [],
      on_receive: [%{"plugin" => "respond", "settings" => %{"status" => 201, "body" => "local"}}]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    %{tenant: tenant, url: "http://127.0.0.1:#{upstream.port}"}
  end

  test "the assistant's call passes the pipelines and is recorded marked and masked", ctx do
    assert {:ok, %{status: 200, body: "hello"}} =
             InternalHttpClient.request(
               "POST",
               ctx.url <> "/assistant-call",
               [{"x-api-key", @api_key}, {"content-type", "application/json"}],
               ~s({"model":"m"}),
               tenant_id: ctx.tenant.id,
               assistant_traffic: true
             )

    upstream_request = next_upstream_request()
    assert upstream_request =~ "x-api-key: " <> String.downcase(@api_key)
    refute upstream_request =~ AssistantTraffic.header()

    headers = row_headers(ctx.tenant.id, "/assistant-call")
    assert headers[AssistantTraffic.header()] == "1"
    assert headers["x-api-key"] == DataRedactor.redacted_value()
    refute inspect(headers) =~ @api_key
  end

  test "a client's own marker proves nothing: pipelines apply, nothing is marked", ctx do
    assert {:ok, %{status: 201, body: "local"}} =
             InternalHttpClient.request(
               "POST",
               ctx.url <> "/forged-call",
               [{"Alternera-Assistant-Traffic", "1"}, {"x-api-key", @api_key}],
               ~s({"model":"m"}),
               tenant_id: ctx.tenant.id
             )

    refute_received {:upstream_request, _}

    headers = row_headers(ctx.tenant.id, "/forged-call")
    refute AssistantTraffic.marked?(headers)
    assert headers["x-api-key"] == @api_key
  end

  defp row_headers(tenant_id, url_suffix, attempts \\ 150) do
    case TrafficRepo.query(
           "SELECT request_headers FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2",
           [Ecto.UUID.dump!(tenant_id), "%" <> url_suffix]
         ) do
      {:ok, %{rows: [[headers]]}} ->
        headers

      _ when attempts > 0 ->
        Process.sleep(20)
        row_headers(tenant_id, url_suffix, attempts - 1)

      other ->
        flunk("no recorded row for #{url_suffix}: #{inspect(other)}")
    end
  end

  ## ── an upstream that answers 200 "hello" and reports what it got ──────

  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    pid = spawn_link(fn -> accept_loop(listener, parent) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    %{port: port}
  end

  defp accept_loop(listener, parent) do
    case :gen_tcp.accept(listener, 30_000) do
      {:ok, sock} ->
        spawn(fn -> serve(sock, parent) end)
        accept_loop(listener, parent)

      {:error, _} ->
        :ok
    end
  end

  defp serve(sock, parent) do
    request = read_request(sock, <<>>)
    send(parent, {:upstream_request, request})

    :gen_tcp.send(
      sock,
      "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello"
    )

    :gen_tcp.close(sock)
  end

  # The head and the Content-Length body after it.
  defp read_request(sock, acc) do
    with [head, body] <- :binary.split(acc, "\r\n\r\n"),
         declared = content_length(head),
         true <- byte_size(body) >= declared do
      acc
    else
      _ ->
        case :gen_tcp.recv(sock, 0, 5_000) do
          {:ok, bytes} -> read_request(sock, acc <> bytes)
          _ -> acc
        end
    end
  end

  defp content_length(head) do
    case Regex.run(~r/content-length:\s*(\d+)/i, head) do
      [_, n] -> String.to_integer(n)
      nil -> 0
    end
  end

  defp next_upstream_request do
    receive do
      {:upstream_request, request} -> String.downcase(request)
    after
      5_000 -> flunk("the upstream got no request")
    end
  end
end
