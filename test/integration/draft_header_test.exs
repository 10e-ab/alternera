defmodule Alternera.Integration.DraftHeaderTest do
  @moduledoc """
  The `Alternera-Draft` header at the doors (`Proxy.DraftCall`): it leaves
  every head before anything else reads it, so neither its name nor the token
  reaches an upstream, a recording or a log line, over HTTP/1.1, HTTP/2, the
  bridges, a WebSocket upgrade, an h2c offer and a CONNECT; and a header that
  is not accepted is refused with nothing run and nothing dialled.
  """

  # async: false — shared listeners, named sign-in caches and site tables.
  use Alternera.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :secure_ingress
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Alternera.DraftTokenFixtures
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers
  import Alternera.SpecsFixtures, only: [member: 2]
  import ExUnit.CaptureLog

  alias Alternera.H2TestClient
  alias Alternera.Pipelines.Engine
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.DraftCall
  alias Alternera.SecureIngressTestHelpers, as: Forward
  alias Alternera.Test.MtlsFixtures
  alias Alternera.TestHelpers
  alias Alternera.TrafficRepo

  @refused "The Alternera-Draft header was not accepted. Nothing was run."

  setup do
    # The suite logs nothing below its own level; a leak is looked for in all of it.
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    Forward.configure_endpoint_cert!()
    Forward.put_boot_feature(:secure_ingress, true)
    listeners = start_reverse_listeners!()
    %{port: forward_port} = Forward.start_forward_proxy!()

    tenant = create_reverse_tenant!()
    admin = member(tenant, "tenant_admin")
    # Its draft is of a pipeline on another host: a call it runs goes on to
    # the upstream.
    elsewhere = pipeline!(tenant, "elsewhere.test", [respond("elsewhere")])
    request = request!(tenant, admin, [elsewhere])
    draft!(request, admin, elsewhere, %{})
    upstream = start_upstream!(keep_alive: true)
    host = unique_hostname("draft")
    site = create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)
    {_caller, key} = client_with_key!(tenant, site)
    client = TestHelpers.create_client(tenant, %{auth_methods: [:password], auth_match: :any})

    %{
      tenant: tenant,
      request: request,
      token: token!(tenant, admin, request),
      upstream: upstream,
      host: host,
      site: site,
      client: client,
      key: "Authorization: Bearer #{key}",
      http_port: listeners.http_port,
      forward_port: forward_port,
      auth: Forward.basic_auth_header(client.username, client.__metadata__[:plaintext_password])
    }
  end

  # One request at the forward door with `lines` as extra header lines.
  defp forward(ctx, path, lines, opts \\ []) do
    authority = "127.0.0.1:#{opts[:port] || ctx.upstream.port}"
    body = opts[:body] || ""

    raw =
      "#{opts[:method] || "GET"} http://#{authority}#{path} HTTP/1.1\r\nHost: #{authority}\r\n" <>
        "#{ctx.auth}\r\n" <> Enum.map_join(lines, &(&1 <> "\r\n")) <> "\r\n" <> body

    raw_h1_request(ctx.forward_port, raw)
  end

  defp reverse(ctx, path, lines) do
    raw = "GET #{path} HTTP/1.1\r\nHost: #{ctx.host}\r\n" <> Enum.map_join(lines, &(&1 <> "\r\n"))
    raw_h1_request(ctx.http_port, raw <> "\r\n")
  end

  defp accept_draft_calls!(ctx, attrs \\ %{}),
    do:
      update_reverse_site!(
        ctx.site,
        Map.merge(%{accept_draft_calls: true, sign_in: :optional}, attrs)
      )

  defp h2(ctx, opts \\ []) do
    H2TestClient.connect(
      ctx.tenant.id,
      Keyword.merge([auth_info: %{client_id: ctx.client.id}], opts)
    )
  end

  defp h2_get(conn, sid, authority, path, extra) do
    headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", authority},
      {":path", path}
    ]

    conn |> H2TestClient.send_request(sid, headers ++ extra) |> H2TestClient.read_response(sid)
  end

  defp prefer_h2!(ctx) do
    tenant =
      ctx.tenant
      |> Ash.Changeset.for_update(:update, %{outbound_protocol_preference: :http2},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
  end

  # An HTTP/2 upstream that sends each request's decoded headers here.
  defp h2_upstream! do
    test = self()

    "127.0.0.1:" <> port =
      authority =
      H2TestClient.start_raw_upstream(fn headers ->
        send(test, {:h2_upstream, headers})
        [{:headers, [{":status", "200"}], false}, {:data, "h2-ok", true}]
      end)

    {authority, String.to_integer(port)}
  end

  defp refute_leaked(term, token) do
    text = term |> inspect(limit: :infinity, printable_limit: :infinity) |> String.downcase()
    refute text =~ "alternera-draft"
    refute text =~ String.downcase(token)
  end

  # `Connection: Alternera-Draft` is recorded as the client sent it: it says
  # that the header was there and nothing of the token.
  defp without_connection(row),
    do: update_in(row, ["request_headers"], &Map.drop(&1, ["connection", "Connection"]))

  # The one row recorded for `path`, whole, as text.
  defp row(ctx, path) do
    TestHelpers.assert_eventually(fn ->
      assert [_one] = rows(ctx, path)
    end)

    [row] = rows(ctx, path)
    row
  end

  defp rows(ctx, path) do
    sql =
      "SELECT row_to_json(e)::text FROM http_exchanges e " <>
        "WHERE tenant_id = $1 AND url LIKE $2 AND status_code IS NOT NULL"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(ctx.tenant.id), "%" <> path <> "%"]) do
      {:ok, %{rows: rows}} -> Enum.map(rows, fn [json] -> Jason.decode!(json) end)
      {:error, _error} -> []
    end
  end

  defp assert_refused(response, body \\ @refused) do
    assert response.status == 403
    assert response.body == body
    assert header_value(response.headers, "cache-control") == "private, no-store"
  end

  defp assert_refused_row(ctx, path, token) do
    row = row(ctx, path)

    assert %{
             "status_code" => 403,
             "termination" => "proxy_refused",
             "termination_reason" => "draft_not_accepted"
           } = row

    # A CONNECT's row says nothing of the upstream, whatever refused it.
    if row["method"] != "CONNECT", do: assert(row["upstream"] == "not_called")

    row
    |> without_connection()
    |> Map.drop(["termination_reason", "response_text_body"])
    |> refute_leaked(token)

    row
  end

  describe "a good token over HTTP/1.1" do
    test "neither the header nor the token reaches the upstream, the recording or the log", ctx do
      shapes = [
        ["Alternera-Draft: #{ctx.token}"],
        ["ALTERNERA-DRAFT: #{ctx.token}"],
        ["alternera-draft:#{ctx.token}  "],
        ["Connection: Alternera-Draft", "Alternera-Draft: #{ctx.token}"],
        ["Connection: keep-alive, alternera-draft", "aLtErNeRa-DrAfT: #{ctx.token}"]
      ]

      log =
        capture_log([level: :debug], fn ->
          for {lines, n} <- Enum.with_index(shapes) do
            assert {:ok, %{status: 200}} = forward(ctx, "/good-#{n}", lines)
            refute_leaked(without_connection(row(ctx, "/good-#{n}")), ctx.token)
          end
        end)

      assert length(String.split(log, "was used for the first time")) == 2
      requests = upstream_requests(ctx.upstream)
      assert length(requests) == length(shapes)
      for raw <- requests, do: refute_leaked(raw, ctx.token)
      assert log =~ "["
      refute log =~ ctx.token
    end

    test "at a site that accepts it; the other headers go on as they came", ctx do
      accept_draft_calls!(ctx)

      assert {:ok, %{status: 200}} =
               reverse(ctx, "/site-good", [
                 ctx.key,
                 "Alternera-Draft: #{ctx.token}",
                 "X-Other: Kept"
               ])

      assert [raw] = upstream_requests(ctx.upstream)
      refute_leaked(raw, ctx.token)
      assert raw =~ "X-Other: Kept"
      refute_leaked(row(ctx, "/site-good"), ctx.token)
    end

    test "at the forward door opens no pipeline that refuses the client without it", ctx do
      admin = member(ctx.tenant, "tenant_admin")
      guarded = pipeline!(ctx.tenant, "127.0.0.1", [respond("live")], %{access_groups: ["staff"]})
      request = request!(ctx.tenant, admin, [guarded])

      draft!(request, admin, guarded, %{access_groups: [], implementation: [respond("draft")]})
      Engine.clear_cache(ctx.tenant.id)
      header = "Alternera-Draft: #{token!(ctx.tenant, admin, request)}"

      assert {:ok, %{status: 403}} = forward(ctx, "/guarded", [])
      assert {:ok, %{status: 403}} = forward(ctx, "/guarded", [header])
      assert upstream_request_count(ctx.upstream) == 0
    end

    test "through the bridge to an HTTP/2 upstream", ctx do
      prefer_h2!(ctx)
      {_authority, port} = h2_upstream!()

      assert {:ok, %{status: 200}} =
               forward(ctx, "/bridge", ["Alternera-Draft: #{ctx.token}"], port: port)

      assert_received {:h2_upstream, headers}
      refute_leaked(headers, ctx.token)
    end

    test "an h2c offer is not taken: the call is served as HTTP/1.1", ctx do
      offer = [
        "Connection: Upgrade, HTTP2-Settings",
        "Upgrade: h2c",
        "HTTP2-Settings: AAMAAABkAAQAAP__"
      ]

      Forward.set_tenant!(ctx.tenant, %{allowed_inbound_protocols: [:http1, :h2c]})
      {:ok, sock} = open_http_client(ctx.forward_port)
      authority = "127.0.0.1:#{ctx.upstream.port}"

      head = fn path, lines ->
        "GET http://#{authority}#{path} HTTP/1.1\r\nHost: #{authority}\r\n#{ctx.auth}\r\n" <>
          Enum.map_join(offer ++ lines, &(&1 <> "\r\n")) <> "\r\n"
      end

      :ok = send_raw(sock, head.("/h2c", ["Alternera-Draft: #{ctx.token}"]))
      assert {:ok, %{status: 200}} = recv_http_response(sock)
      close_client(sock)
      assert [raw] = upstream_requests(ctx.upstream)
      refute_leaked(raw, ctx.token)

      # The same offer without the header is taken, so the above is the header's doing.
      {:ok, sock} = open_http_client(ctx.forward_port)
      :ok = send_raw(sock, head.("/h2c", []))
      assert {:ok, "HTTP/1.1 101" <> _rest} = :gen_tcp.recv(sock.socket, 0, 5_000)
      close_client(sock)
    end

    test "a WebSocket upgrade", ctx do
      accept_draft_calls!(ctx)

      upgrade = [
        "Upgrade: websocket",
        "Connection: Upgrade, Alternera-Draft",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
        "Sec-WebSocket-Version: 13"
      ]

      # The upstream answers 200, which is relayed as it is.
      _answer = reverse(ctx, "/ws", upgrade ++ [ctx.key, "Alternera-Draft: #{ctx.token}"])
      assert [raw] = upstream_requests(ctx.upstream)
      assert String.downcase(raw) =~ "upgrade: websocket"
      refute_leaked(raw, ctx.token)

      assert {:ok, response} =
               reverse(ctx, "/ws-bad", upgrade ++ [ctx.key, "Alternera-Draft: no"])

      assert_refused(response)
      assert upstream_request_count(ctx.upstream) == 1
    end

    test "sent as a trailer it is refused", ctx do
      body = "2\r\n{}\r\n0\r\nAlternera-Draft: #{ctx.token}\r\n\r\n"

      log =
        capture_log(fn ->
          assert {:ok, %{status: 400}} =
                   forward(ctx, "/trailer", ["Transfer-Encoding: chunked"],
                     method: "POST",
                     body: body
                   )
        end)

      for raw <- upstream_requests(ctx.upstream), do: refute_leaked(raw, ctx.token)
      assert log =~ "["
      refute log =~ ctx.token
    end

    test "in a query string it names no draft, and is masked in the recording", ctx do
      assert {:ok, %{status: 200}} = forward(ctx, "/query?draft=#{ctx.token}", [])
      row = row(ctx, "/query")
      assert row["url"] =~ "alternera_dt_"
      refute_leaked(Map.delete(row, "original_request"), ctx.token)
      refute_leaked(row, ctx.token)
    end
  end

  describe "a header that is not accepted over HTTP/1.1" do
    test "is refused the same way whatever is wrong, and nothing is dialled or run", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "answers",
        host_pattern: "127.0.0.1",
        enabled: true,
        on_receive: [%{"plugin" => "respond", "settings" => %{"status" => 299, "body" => "ran"}}]
      })

      Engine.clear_cache(ctx.tenant.id)
      unknown = DraftCall.mint()

      shapes = [
        ["Alternera-Draft:"],
        ["Alternera-Draft: nonsense"],
        ["Alternera-Draft: #{unknown}"],
        ["Alternera-Draft: #{ctx.token}", "alternera-draft: #{ctx.token}"],
        ["Alternera-Draft: #{ctx.token}, #{ctx.token}"],
        ["Connection: Alternera-Draft", "Alternera-Draft: #{unknown}"]
      ]

      log =
        capture_log([level: :debug], fn ->
          for {lines, n} <- Enum.with_index(shapes) do
            assert {:ok, response} = forward(ctx, "/bad-#{n}", lines)
            assert_refused(response)
            row = assert_refused_row(ctx, "/bad-#{n}", ctx.token)
            refute inspect(row, limit: :infinity, printable_limit: :infinity) =~ unknown
            assert row["applied_pipeline_ids"] in [nil, []]
          end
        end)

      assert upstream_connection_count(ctx.upstream) == 0
      assert log =~ "["
      refute log =~ ctx.token
      refute log =~ unknown
      assert log =~ "draft call refused"
    end

    test "a site refuses it until an admin switched it on", ctx do
      assert {:ok, response} = reverse(ctx, "/off", ["Alternera-Draft: #{ctx.token}"])
      assert_refused(response)
      assert_refused_row(ctx, "/off", ctx.token)
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "another tenant's token is refused", ctx do
      other = create_reverse_tenant!()
      admin = member(other, "tenant_admin")
      token = token!(other, admin, request!(other, admin))
      assert {:ok, response} = forward(ctx, "/other", ["Alternera-Draft: #{token}"])
      assert_refused(response)
      assert_refused_row(ctx, "/other", token)
    end

    test "a missing sign-in is 401 before the token is looked at", ctx do
      accept_draft_calls!(ctx, %{sign_in: :required})
      key = AuthRateLimiter.draft_key({127, 0, 0, 1})

      for token <- [ctx.token, "nonsense"] do
        assert {:ok, response} = reverse(ctx, "/unsigned", ["Alternera-Draft: #{token}"])
        assert %{status: 401, body: "Unauthorized"} = response
      end

      assert AuthRateLimiter.get_failure_count(key) == 0
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "a good one of a client that did not sign in is refused, and says why in the monitor",
         ctx do
      key = AuthRateLimiter.draft_key({127, 0, 0, 1})

      for {sign_in, n} <- Enum.with_index([:open, :optional]) do
        accept_draft_calls!(ctx, %{sign_in: sign_in})
        assert {:ok, response} = reverse(ctx, "/alone-#{n}", ["Alternera-Draft: #{ctx.token}"])
        assert_refused(response)
        row = assert_refused_row(ctx, "/alone-#{n}", ctx.token)
        assert inspect(row["metadata"]) =~ "the client did not sign in"
      end

      opts = [auth_info: %{}, reverse: reverse_opts(ctx, true)]

      assert {_conn, "403", @refused, _} =
               h2_get(h2(ctx, opts), 1, ctx.host, "/alone-h2", [{"alternera-draft", ctx.token}])

      assert AuthRateLimiter.get_failure_count(key) == 0
      assert upstream_connection_count(ctx.upstream) == 0
      assert {:ok, %{status: 200}} = reverse(ctx, "/no-token", [])
    end

    test "too many bad ones get 429, and other calls from the address go on", ctx do
      statuses =
        for n <- 1..15 do
          {:ok, response} = forward(ctx, "/many-#{n}", ["Alternera-Draft: bad"])

          if response.status == 429 do
            assert header_value(response.headers, "retry-after") =~ ~r/^\d+$/
            assert header_value(response.headers, "cache-control") == "private, no-store"
          end

          response.status
        end

      assert hd(statuses) == 403
      assert List.last(statuses) == 429
      assert {:ok, %{status: 200}} = forward(ctx, "/ordinary", [])
      assert {:ok, %{status: 200}} = reverse(ctx, "/ordinary-site", [])
      assert {:ok, %{status: 200}} = forward(ctx, "/good", ["Alternera-Draft: #{ctx.token}"])
    end

    test "on one connection it is each request's own", ctx do
      accept_draft_calls!(ctx)
      {:ok, sock} = open_http_client(ctx.http_port)

      send_get = fn path, line ->
        :ok = send_raw(sock, "GET #{path} HTTP/1.1\r\nHost: #{ctx.host}\r\n#{line}\r\n")
        {:ok, response} = recv_http_response(sock)
        response
      end

      assert %{status: 200} = send_get.("/one", "#{ctx.key}\r\nAlternera-Draft: #{ctx.token}\r\n")
      assert_refused(send_get.("/two", "#{ctx.key}\r\nAlternera-Draft: bad\r\n"))
      assert %{status: 200} = send_get.("/three", "")
      close_client(sock)
    end
  end

  describe "over HTTP/2" do
    test "a good token: to an HTTP/1.1 and to an HTTP/2 upstream", ctx do
      log =
        capture_log([level: :debug], fn ->
          conn = h2(ctx)
          h1_authority = "127.0.0.1:#{ctx.upstream.port}"
          header = [{"alternera-draft", ctx.token}]
          {conn, "200", _body, _headers} = h2_get(conn, 1, h1_authority, "/h2-to-h1", header)
          assert Enum.any?(upstream_requests(ctx.upstream), &(&1 =~ "/h2-to-h1"))
          refute_leaked(upstream_requests(ctx.upstream), ctx.token)
          refute_leaked(row(ctx, "/h2-to-h1"), ctx.token)

          prefer_h2!(ctx)
          {authority, _port} = h2_upstream!()
          {_conn, "200", "h2-ok", _headers} = h2_get(conn, 3, authority, "/h2-to-h2", header)
          assert_received {:h2_upstream, headers}
          refute_leaked(headers, ctx.token)
          refute_leaked(row(ctx, "/h2-to-h2"), ctx.token)
        end)

      assert log =~ "["
      refute log =~ ctx.token
    end

    test "a bad one is refused on its stream; the next stream is served", ctx do
      authority = "127.0.0.1:#{ctx.upstream.port}"

      shapes = [
        [{"alternera-draft", ""}],
        [{"alternera-draft", DraftCall.mint()}],
        [{"alternera-draft", ctx.token}, {"alternera-draft", ctx.token}]
      ]

      conn =
        for {extra, n} <- Enum.with_index(shapes), reduce: h2(ctx) do
          conn ->
            {conn, status, body, headers} =
              h2_get(conn, 2 * n + 1, authority, "/h2-bad-#{n}", extra)

            assert {status, body} == {"403", @refused}
            assert {"cache-control", "private, no-store"} in headers
            assert_refused_row(ctx, "/h2-bad-#{n}", ctx.token)
            conn
        end

      assert upstream_connection_count(ctx.upstream) == 0
      assert {_conn, "200", _body, _headers} = h2_get(conn, 9, authority, "/h2-next", [])
    end

    test "a site that does not accept it refuses it", ctx do
      conn = h2(ctx, reverse: reverse_opts(ctx, false))
      header = [{"alternera-draft", ctx.token}]
      assert {_conn, "403", @refused, _headers} = h2_get(conn, 1, ctx.host, "/h2-off", header)

      accept_draft_calls!(ctx)
      conn = h2(ctx, reverse: reverse_opts(ctx, true))
      assert {_conn, "200", _body, _headers} = h2_get(conn, 1, ctx.host, "/h2-on", header)
      assert [raw] = upstream_requests(ctx.upstream)
      refute_leaked(raw, ctx.token)
    end

    test "a trailer of that name goes no further", ctx do
      trailers = [{"alternera-draft", ctx.token}, {"x-sum", "1"}]
      assert {nil, _} = DraftCall.take([{"x-sum", "1"}])

      alias Alternera.Proxy.Streaming.Bridge.TrailerTranslator
      assert TrailerTranslator.h2_trailers_to_chunked(trailers) == [{"x-sum", "1"}]
      assert TrailerTranslator.chunked_trailers_to_h2(trailers) == [{"x-sum", "1"}]
    end
  end

  describe "on a CONNECT" do
    test "the plain leg refuses it, dials nothing and records no token", ctx do
      sock = Forward.tcp_connect!(ctx.forward_port)
      target = "127.0.0.1:#{ctx.upstream.port}"

      log =
        capture_log([level: :debug], fn ->
          :ok =
            :gen_tcp.send(
              sock,
              "CONNECT #{target} HTTP/1.1\r\nHost: #{target}\r\n#{ctx.auth}\r\n" <>
                "Alternera-Draft: #{ctx.token}\r\n\r\n"
            )

          {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
          assert response =~ "HTTP/1.1 403"
          assert response =~ "cache-control: private, no-store"
          assert response =~ @refused
          assert_refused_row(ctx, target, ctx.token)
        end)

      assert log =~ "["
      refute log =~ ctx.token
      assert upstream_connection_count(ctx.upstream) == 0
    end

    test "the TLS leg does the same", ctx do
      {:ok, sock} =
        MtlsFixtures.mtls_client(ctx.forward_port, identity: :none, alpn: ["http/1.1"])

      target = "127.0.0.1:#{ctx.upstream.port}"

      :ok =
        :ssl.send(
          sock,
          "CONNECT #{target} HTTP/1.1\r\n#{ctx.auth}\r\nALTERNERA-DRAFT: #{ctx.token}\r\n\r\n"
        )

      assert {:ok, response} = Forward.recv_response(sock)
      assert response =~ "HTTP/1.1 403"
      assert response =~ @refused
      assert_refused_row(ctx, target, ctx.token)
      assert upstream_connection_count(ctx.upstream) == 0
    end
  end

  defp reverse_opts(ctx, accepts?) do
    %{
      site_id: ctx.site.id,
      fixed_upstream: %{scheme: :http, host: "127.0.0.1", port: ctx.upstream.port},
      host_header_policy: :preserve,
      forward_headers: false,
      accept_draft_calls: accepts?,
      client_ip: "127.0.0.1"
    }
  end
end
