defmodule AlterneraProxy.Integration.ReverseProxyAnswerOnlyTest do
  @moduledoc """
  A reverse site with no upstream (answer-only) at the plain HTTP/1.1 door
  and for a WebSocket handshake: its pipelines answer, a request no pipeline
  answered or moved to another host gets the proxy's own 404 (recorded as
  `proxy_refused` / `no_upstream`, never dialed), and the connection stays
  open for the client's next request. A rewrite to another host is still
  dialed. The HTTP/2 door's twin is in `ReverseProxyH2Test`.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.ReverseProxyTestHelpers
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.ReverseProxy.SiteCache
  alias AlterneraProxy.TrafficRepo

  setup do
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("answer-only")
    site = create_reverse_site!(tenant, hostname: host, answer_only: true)
    moved_target = start_upstream!(body: "moved-target-ok")

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "answer-only: respond",
      host_pattern: host,
      enabled: true,
      priority: 10,
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/answered"}],
      on_receive: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{
            "status" => 200,
            "body" => "pipeline-answer",
            "content_type" => "text/plain"
          }
        }
      ]
    })

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "answer-only: path-only rewrite",
      # Rewrites, then carries on (a Continue): to the moved host, or the 404.
      continue: true,
      host_pattern: host,
      enabled: true,
      priority: 20,
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/path-only"}],
      request_transformations: [
        %{"type" => "rewrite_url", "target_url" => "http://#{host}/elsewhere"}
      ]
    })

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "answer-only: moved",
      # Rewrites, then carries on (a Continue): to the moved host, or the 404.
      continue: true,
      host_pattern: host,
      enabled: true,
      priority: 30,
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/moved"}],
      request_transformations: [
        %{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{moved_target.port}"}
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)

    %{
      http_port: listeners.http_port,
      tenant: tenant,
      host: host,
      site: site,
      moved_target: moved_target
    }
  end

  test "the site cache holds the site with no upstream", ctx do
    assert {:ok, %{site_id: site_id, upstream: nil}} = SiteCache.match(ctx.host)
    assert site_id == ctx.site.id
  end

  test "a pipeline answers", ctx do
    assert {:ok, %{status: 200, body: "pipeline-answer"}} =
             h1_request(ctx.http_port, "GET", "/answered", [{"Host", ctx.host}])
  end

  test "a request no pipeline answered gets 404, recorded and never dialed", ctx do
    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/missing", [{"Host", ctx.host}])

    assert response.status == 404
    assert response.body == "Not Found"
    assert header_value(response.headers, "content-type") =~ "text/plain"

    assert_eventually(fn ->
      assert [
               [
                 404,
                 "proxy_refused",
                 "no_upstream",
                 "awaiting_response_head",
                 "not_called",
                 nil,
                 "reverse"
               ]
             ] =
               exchange_rows(
                 ctx.tenant.id,
                 "/missing",
                 "status_code, termination, termination_reason, termination_phase, upstream, " <>
                   "outbound_connection_id, direction"
               )
    end)
  end

  test "the connection stays open after the 404, with a request body drained", ctx do
    {:ok, client} = open_http_client(ctx.http_port)

    try do
      :ok =
        send_raw(
          client,
          "POST /missing-post HTTP/1.1\r\nHost: #{ctx.host}\r\n" <>
            "Content-Length: 11\r\n\r\nhello world"
        )

      assert {:ok, first} = recv_http_response(client)
      assert first.status == 404
      assert header_value(first.headers, "connection") == "keep-alive"

      :ok =
        send_raw(
          client,
          "GET /answered HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
        )

      assert {:ok, %{status: 200, body: "pipeline-answer"}} = recv_http_response(client)
    after
      close_client(client)
    end
  end

  test "a HEAD gets 404 with no body", ctx do
    {:ok, client} = open_http_client(ctx.http_port)

    try do
      :ok = send_raw(client, "HEAD /missing-head HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n")
      assert {:ok, head} = recv_http_response(client)
      assert head.status == 404
      assert header_value(head.headers, "content-length") == "0"

      # Nothing followed the head: the next response is the next request's.
      :ok =
        send_raw(
          client,
          "GET /answered HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
        )

      assert {:ok, %{status: 200, body: "pipeline-answer"}} = recv_http_response(client)
    after
      close_client(client)
    end
  end

  test "a rewrite of the path alone is not a move: 404", ctx do
    assert {:ok, %{status: 404}} =
             h1_request(ctx.http_port, "GET", "/path-only", [{"Host", ctx.host}])

    assert upstream_connection_count(ctx.moved_target) == 0
  end

  test "a rewrite to another host is dialed", ctx do
    assert {:ok, %{status: 200, body: "moved-target-ok"}} =
             h1_request(ctx.http_port, "GET", "/moved", [{"Host", ctx.host}])

    assert upstream_request_count(ctx.moved_target) == 1
  end

  test "a WebSocket handshake no pipeline answered gets 404", ctx do
    assert {:ok, response} =
             raw_h1_request(
               ctx.http_port,
               "GET /ws HTTP/1.1\r\nHost: #{ctx.host}\r\n" <>
                 "Upgrade: websocket\r\nConnection: Upgrade\r\n" <>
                 "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" <>
                 "Sec-WebSocket-Version: 13\r\n\r\n"
             )

    assert response.status == 404

    assert_eventually(fn ->
      assert [[404, "proxy_refused", "no_upstream"]] =
               exchange_rows(
                 ctx.tenant.id,
                 "/ws",
                 "status_code, termination, termination_reason"
               )
    end)
  end

  defp exchange_rows(tenant_id, url_fragment, cols) do
    sql = "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment]) do
      {:ok, %{rows: rows}} -> rows
      {:error, _} -> []
    end
  end
end
