defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecDispatchTest do
  @moduledoc """
  Pipeline/mock dispatch parity for `H2HolderCodec` (feature 024, T008–T012).

  Two layers of coverage:

    * **Unit tests** (run by default) — the pure dispatch glue
      (`build_pipeline_request/2`, `run_test_executor/3`).

    * **Integration tests** (tagged `:integration`) — drive
      `handle_connection/2` end to end over a loopback socket pair against a
      real Bandit upstream with DB-backed mocks and pipelines, verifying that:

        1. A URL/header-only mock fires before upstream is contacted.
        2. A header-mutation pipeline is applied before forwarding (the upstream
           sees the mutated header).
        3. A body-matcher mock fires after the inspection buffer fills.
        4. Pipeline + mock combination: the pipeline's mutation is the input the mock
           matches against.
        5. Over-cap body: body matchers skip, URL-only mocks still fire.

  The upstream is a plug that reports every request it receives back to the
  test process, so "the mock fired before upstream was contacted" is asserted
  positively (`refute_receive {:upstream_hit, _}`) rather than inferred from
  a response body that a working upstream could also have produced.

  Async, with `@moduletag :use_traffic_repo`: `H2TestClient` starts the codec
  with the test's `$callers`, so the codec and what it starts reach the
  test's private sandbox connections.

  The H2 client lives in `AlterneraProxy.H2TestClient`; this file is its first
  consumer.
  """

  use AlterneraProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  import AlterneraProxy.TestHelpers,
    only: [assert_eventually: 1, create_proxy_user: 1, create_proxy_user: 2, create_tenant: 0]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.StreamBudget
  alias AlterneraProxy.Proxy.Streaming.{H2HolderCodec, H2HpackCodecPair}
  alias AlterneraProxy.Testing.{Test, TestMatcher}

  describe "pipeline_request shape (unit)" do
    test "build_pipeline_request/2 constructs a proxy-pipeline request from decoded H2 headers" do
      decoded = [
        {":method", "POST"},
        {":scheme", "https"},
        {":authority", "api.example.com:8443"},
        {":path", "/v1/items?id=42&tag=x"},
        {"x-tenant", "acme"},
        {"content-type", "application/json"}
      ]

      state = %{tenant_id: "tenant-A", client_ip: "203.0.113.5"}

      req = H2HolderCodec.build_pipeline_request(state, decoded)

      assert req.method == "POST"
      assert req.scheme == "https"
      assert req.host == "api.example.com"
      assert req.port == 8443
      assert req.path == "/v1/items"
      assert req.query_string == "id=42&tag=x"
      assert req.url == "https://api.example.com:8443/v1/items?id=42&tag=x"
      assert req.headers["x-tenant"] == "acme"
      assert req.headers["content-type"] == "application/json"
      # Pseudo-headers MUST NOT appear in the regular headers map.
      refute Map.has_key?(req.headers, ":method")
      refute Map.has_key?(req.headers, ":authority")
      assert req.tenant_id == "tenant-A"
      assert req.client_ip == "203.0.113.5"
      assert req.body == <<>>
    end

    test "build_pipeline_request/2 defaults port from scheme when :authority omits port" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "api.example.com"},
        {":path", "/"}
      ]

      req = H2HolderCodec.build_pipeline_request(%{tenant_id: "t", client_ip: nil}, decoded)
      assert req.port == 443

      http_decoded =
        decoded
        |> List.keyreplace(":scheme", 0, {":scheme", "http"})

      req2 = H2HolderCodec.build_pipeline_request(%{tenant_id: "t", client_ip: nil}, http_decoded)
      assert req2.port == 80
    end

    test "run_test_executor/3 returns :no_mock when tenant_id is nil (no DB lookup)" do
      # Nil-tenant short-circuit — the codec exits without ever calling
      # TestExecutor or the pipeline engine. Preserves the 'no tenant configured'
      # plain-forwarding behavior.
      assert H2HolderCodec.run_test_executor(%{tenant_id: nil, client_ip: nil}, [], <<>>) ==
               :no_mock
    end
  end

  # ── Integration harness ──────────────────────────────────────────────────

  # Reports every request it serves to the test process, so a test can assert
  # that the upstream was NOT reached without relying on the response body.
  defmodule SpyPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      parent = Keyword.fetch!(opts, :parent)
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 5_000_000)

      send(
        parent,
        {:upstream_hit,
         %{
           method: conn.method,
           path: conn.request_path,
           headers: conn.req_headers,
           body: body
         }}
      )

      injected =
        conn
        |> Plug.Conn.get_req_header("x-injected-by-pipeline")
        |> List.first()
        |> Kernel.||("MISSING")

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "upstream:" <> injected)
    end
  end

  defp start_upstream, do: start_bandit({SpyPlug, parent: self()})

  # A mock. `conditions` is the map the ConditionEvaluator walks; `body` is
  # what it answers with, chosen per-mock so a test can tell which one fired.
  defp create_mock(tenant, name, conditions, body) do
    {:ok, mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: name,
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: conditions,
        status_code: 200,
        response_text_body: body,
        response_headers: %{"content-type" => "text/plain"}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    mock
  end

  defp create_header_pipeline(tenant, header, value, opts \\ []) do
    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "inject #{header}",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: Keyword.get(opts, :continue, false),
        conditions: Keyword.get(opts, :conditions, []),
        request_transformations: [%{"type" => "headers", "add" => %{header => value}}]
      })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    pipeline
  end

  # Body-condition matching is off until the tenant turns it on; the other H2
  # codec tests leave it off, which is why none of them hold a stream for its
  # body.
  defp allow_body_matching(tenant, cap_bytes) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(
        :update,
        %{body_matching_enabled: true, body_match_max_bytes: cap_bytes},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  @buffered_event [:alternera_proxy, :streaming, :body_inspection, :buffered]

  # Telemetry is global and this module is async: only this test's tenant.
  defp watch_buffered_bodies(%{id: tenant_id}) do
    test_pid = self()
    handler_id = {:h2_dispatch_buffered, System.unique_integer()}

    :telemetry.attach(
      handler_id,
      @buffered_event,
      fn _event, _measurements, metadata, _config ->
        if metadata.tenant_id == tenant_id, do: send(test_pid, {:buffered, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp body_mock_conditions(path, needle) do
    %{
      "1" => %{"type" => "method", "value" => "POST", "enabled" => true},
      "2" => %{"type" => "path", "pattern" => path, "operator" => "equals", "enabled" => true},
      "3" => %{
        "type" => "request_body",
        "operator" => "contains",
        "value" => needle,
        "enabled" => true
      }
    }
  end

  describe "dispatch parity (integration)" do
    @describetag :integration

    test "URL/header-only mock fires before upstream is contacted" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      create_mock(
        tenant,
        "GET /mocked",
        %{
          "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
          "2" => %{
            "type" => "path",
            "pattern" => "/mocked",
            "operator" => "equals",
            "enabled" => true
          }
        },
        "served-by-mock"
      )

      conn = connect(tenant.id)
      conn = send_request(conn, 1, get_headers(authority, "/mocked"))
      {_conn, status, body, _} = read_response(conn, 1)

      assert status == "200"
      assert body == "served-by-mock"

      # The load-bearing half: a mock that matches on URL alone must short
      # circuit at HEADERS time. The upstream is live and reachable, so if the
      # codec dialed it this would arrive.
      refute_receive {:upstream_hit, _}, 300
    end

    test "an auto-mock UPDATE request bypasses a matching mock and reaches upstream" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      create_mock(
        tenant,
        "GET /mocked",
        %{
          "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
          "2" => %{
            "type" => "path",
            "pattern" => "/mocked",
            "operator" => "equals",
            "enabled" => true
          }
        },
        "served-by-mock"
      )

      # Control: without the mutation headers the mock answers.
      conn = connect(tenant.id)
      conn = send_request(conn, 1, get_headers(authority, "/mocked"))
      {_conn, "200", "served-by-mock", _} = read_response(conn, 1)
      refute_receive {:upstream_hit, _}, 300

      # An UPDATE must hit the upstream so the auto-mock hook records the
      # REAL response. Before the guard, H2 answered this from the mock and
      # re-recorded the mock's own stale body as the upstream's.
      update_headers =
        get_headers(authority, "/mocked") ++
          [{"alternera-proxy-test-id", "update-me"}, {"alternera-proxy-test-update", "mock"}]

      # The headers act only for a proxy user that is opted in.
      opted_in = create_proxy_user(tenant, %{test_control_headers: true})

      conn =
        connect(tenant.id, auth_info: %{record_exchange: false, proxy_user_id: opted_in.id})

      conn = send_request(conn, 1, update_headers)
      {_conn, status, body, _} = read_response(conn, 1)

      assert status == "200"
      assert body == "upstream:MISSING", "expected the upstream's answer, got #{inspect(body)}"
      assert_receive {:upstream_hit, %{path: "/mocked"}}, 2_000

      # For a proxy user that is not opted in the header is an ordinary
      # request header: the request is matched like any other, and the mock
      # answers it.
      plain = create_proxy_user(tenant)

      conn = connect(tenant.id, auth_info: %{record_exchange: false, proxy_user_id: plain.id})
      conn = send_request(conn, 1, update_headers)
      {_conn, "200", "served-by-mock", _} = read_response(conn, 1)
      refute_receive {:upstream_hit, _}, 300
    end

    test "header-mutation pipeline applied before forwarding (upstream sees the mutated header)" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      create_header_pipeline(tenant, "x-injected-by-pipeline", "yes")

      conn = connect(tenant.id)
      conn = send_request(conn, 1, get_headers(authority, "/forwarded"))
      {_conn, status, body, _} = read_response(conn, 1)

      assert status == "200"

      # Asserted on both sides. The plug echoes what it received…
      assert body == "upstream:yes"

      # …and reports it directly, so a mock or a cached response could not
      # fake this.
      assert_receive {:upstream_hit, hit}, 2_000
      assert hit.path == "/forwarded"
      assert {"x-injected-by-pipeline", "yes"} in hit.headers
    end

    test "body-matcher mock fires after the inspection buffer fills" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"
      body = ~s({"kind":"needle"})

      create_mock(
        tenant,
        "POST /body-match",
        %{
          "1" => %{"type" => "method", "value" => "POST", "enabled" => true},
          "2" => %{
            "type" => "path",
            "pattern" => "/body-match",
            "operator" => "equals",
            "enabled" => true
          },
          "3" => %{
            "type" => "request_body",
            "operator" => "contains",
            "value" => "needle",
            "enabled" => true
          }
        },
        "served-by-body-mock"
      )

      allow_body_matching(tenant, 1_024)
      conn = connect(tenant.id)
      conn = send_request(conn, 1, post_headers(authority, "/body-match"), body)
      {_conn, status, resp_body, _} = read_response(conn, 1)

      # The mock cannot match at HEADERS time (the body is still empty there),
      # so this only passes if the codec deferred the stream, buffered the
      # DATA frame and re-ran matching at END_STREAM.
      assert status == "200"
      assert resp_body == "served-by-body-mock"
      refute_receive {:upstream_hit, _}, 300
    end

    test "pipeline + mock combination: the mock matches the pipeline-mutated headers" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      create_header_pipeline(tenant, "x-injected-by-pipeline", "yes")

      # Keyed to a header the CLIENT never sends — only the pipeline produces it.
      create_mock(
        tenant,
        "GET /pipeline-then-mock",
        %{
          "1" => %{
            "type" => "path",
            "pattern" => "/pipeline-then-mock",
            "operator" => "equals",
            "enabled" => true
          },
          "2" => %{
            "type" => "header",
            "field" => "x-injected-by-pipeline",
            "value" => "yes",
            "operator" => "equals",
            "enabled" => true
          }
        },
        "served-after-pipeline"
      )

      conn = connect(tenant.id)
      conn = send_request(conn, 1, get_headers(authority, "/pipeline-then-mock"))
      {_conn, status, body, _} = read_response(conn, 1)

      # Ordering: pipelines run first, and their output is what mock matching sees.
      # Were it the other way round the mock would never match and the request
      # would go upstream.
      assert status == "200"
      assert body == "served-after-pipeline"
      refute_receive {:upstream_hit, _}, 300
    end

    test "over-cap body: body matcher skipped, URL-only mock still fires" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"
      cap = 64

      create_mock(
        tenant,
        "POST /over-cap (body matcher)",
        %{
          "1" => %{
            "type" => "path",
            "pattern" => "/over-cap",
            "operator" => "equals",
            "enabled" => true
          },
          "2" => %{
            "type" => "request_body",
            "operator" => "contains",
            "value" => "needle",
            "enabled" => true
          }
        },
        "served-by-body-mock"
      )

      create_mock(
        tenant,
        "GET /url-only",
        %{
          "1" => %{
            "type" => "path",
            "pattern" => "/url-only",
            "operator" => "equals",
            "enabled" => true
          }
        },
        "served-by-url-mock"
      )

      allow_body_matching(tenant, cap)
      conn = connect(tenant.id)

      # A body that declares more than the cap is never buffered, so the body
      # condition cannot match — even though the payload does contain the
      # needle.
      over_cap = ~s({"kind":"needle","pad":") <> String.duplicate("x", 4 * cap) <> ~s("})
      assert byte_size(over_cap) > cap

      conn = send_request(conn, 1, post_headers(authority, "/over-cap"), over_cap)
      {conn, status, body, _} = read_response(conn, 1)

      assert status == "200"

      refute body == "served-by-body-mock",
             "the body matcher must not fire for a body the proxy never inspected"

      assert body == "upstream:MISSING"
      assert_receive {:upstream_hit, hit}, 2_000
      assert hit.path == "/over-cap"

      # …and URL matching is unaffected by the over-cap stream that preceded
      # it, on the same connection.
      conn = send_request(conn, 3, get_headers(authority, "/url-only"))
      {_conn, status, body, _} = read_response(conn, 3)

      assert status == "200"
      assert body == "served-by-url-mock"
    end

    test "body matching off: a body condition never matches and nothing is buffered" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"
      watch_buffered_bodies(tenant)

      create_mock(tenant, "POST /off", body_mock_conditions("/off", "needle"), "served-by-mock")

      conn = connect(tenant.id)
      conn = send_request(conn, 1, post_headers(authority, "/off"), ~s({"kind":"needle"}))
      {_conn, status, body, _} = read_response(conn, 1)

      assert status == "200"
      assert body == "upstream:MISSING"
      assert_receive {:upstream_hit, %{path: "/off"}}, 2_000
      refute_receive {:buffered, _}, 100
    end

    test "body matching on: a request no body test can match is not buffered" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"
      watch_buffered_bodies(tenant)

      create_mock(tenant, "POST /wanted", body_mock_conditions("/wanted", "needle"), "mock")
      allow_body_matching(tenant, 1_024)

      # Same tenant, same method, a body that holds the needle: only the path
      # differs, and that is enough to know the body cannot change anything.
      conn = connect(tenant.id)
      conn = send_request(conn, 1, post_headers(authority, "/other"), ~s({"kind":"needle"}))
      {conn, status, body, _} = read_response(conn, 1)

      assert status == "200"
      assert body == "upstream:MISSING"
      assert_receive {:upstream_hit, %{path: "/other"}}, 2_000
      refute_receive {:buffered, _}, 100

      # The request the test is written for is buffered, and matched.
      conn = send_request(conn, 3, post_headers(authority, "/wanted"), ~s({"kind":"needle"}))
      {_conn, status, body, _} = read_response(conn, 3)

      assert status == "200"
      assert body == "mock"
      assert_receive {:buffered, %{tenant_id: tenant_id}}, 500
      assert tenant_id == tenant.id
    end

    test "has_request_body on a pipeline answers from the HEADERS frame" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      # A pipeline's condition value is stored as a string.
      for {value, header} <- [{"true", "x-with-body"}, {"false", "x-without-body"}] do
        create_header_pipeline(tenant, header, "yes",
          continue: true,
          conditions: [%{"type" => "boolean", "field" => "has_request_body", "value" => value}]
        )
      end

      conn = connect(tenant.id)

      # The pipeline runs when HEADERS arrive, before any DATA frame.
      conn = send_request(conn, 1, post_headers(authority, "/with"), ~s({"kind":"x"}))
      {conn, "200", _body, _} = read_response(conn, 1)
      assert_receive {:upstream_hit, %{path: "/with"} = hit}, 2_000
      assert {"x-with-body", "yes"} in hit.headers
      refute {"x-without-body", "yes"} in hit.headers

      # END_STREAM on HEADERS: no body.
      conn = send_request(conn, 3, get_headers(authority, "/without"))
      {conn, "200", _body, _} = read_response(conn, 3)
      assert_receive {:upstream_hit, %{path: "/without"} = hit}, 2_000
      assert {"x-without-body", "yes"} in hit.headers
      refute {"x-with-body", "yes"} in hit.headers

      # `content-length: 0` followed by an empty DATA frame: no body either.
      conn = send_request(conn, 5, post_headers(authority, "/empty"), "")
      {_conn, "200", _body, _} = read_response(conn, 5)
      assert_receive {:upstream_hit, %{path: "/empty"} = hit}, 2_000
      assert {"x-without-body", "yes"} in hit.headers
      refute {"x-with-body", "yes"} in hit.headers
    end

    test "has_request_body on a mock answers from the HEADERS frame, body matching off" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      create_mock(
        tenant,
        "requests with a body",
        %{"1" => %{"type" => "boolean", "field" => "has_request_body", "value" => true}},
        "has-body"
      )

      conn = connect(tenant.id)

      conn = send_request(conn, 1, post_headers(authority, "/with"), ~s({"kind":"x"}))
      {conn, "200", body, _} = read_response(conn, 1)
      assert body == "has-body"
      refute_receive {:upstream_hit, _}, 200

      conn = send_request(conn, 3, get_headers(authority, "/without"))
      {conn, "200", body, _} = read_response(conn, 3)
      assert body == "upstream:MISSING"
      assert_receive {:upstream_hit, %{path: "/without"}}, 2_000

      conn = send_request(conn, 5, post_headers(authority, "/empty"), "")
      {_conn, "200", body, _} = read_response(conn, 5)
      assert body == "upstream:MISSING"
      assert_receive {:upstream_hit, %{path: "/empty"}}, 2_000
    end

    test "has_request_body holds next to a body condition, on a stream held for its body" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      conditions =
        "/held"
        |> body_mock_conditions("needle")
        |> Map.put("4", %{"type" => "boolean", "field" => "has_request_body", "value" => true})

      create_mock(tenant, "POST /held", conditions, "held")
      allow_body_matching(tenant, 1_024)

      conn = connect(tenant.id)
      conn = send_request(conn, 1, post_headers(authority, "/held"), ~s({"kind":"needle"}))
      {_conn, "200", body, _} = read_response(conn, 1)

      assert body == "held"
      refute_receive {:upstream_hit, _}, 200
    end

    test "a body test ahead of a head-only mock decides first, on the real body" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      # `create_mock/4` gives both the same priority, so they are tried in the
      # order they were created: the body test first.
      create_mock(tenant, "POST /both (body)", body_mock_conditions("/both", "needle"), "body")

      create_mock(
        tenant,
        "POST /both (head)",
        %{
          "1" => %{
            "type" => "path",
            "pattern" => "/both",
            "operator" => "equals",
            "enabled" => true
          }
        },
        "head"
      )

      allow_body_matching(tenant, 1_024)
      conn = connect(tenant.id)

      conn = send_request(conn, 1, post_headers(authority, "/both"), ~s({"kind":"needle"}))
      {conn, _status, body, _} = read_response(conn, 1)
      assert body == "body"

      conn = send_request(conn, 3, post_headers(authority, "/both"), ~s({"kind":"other"}))
      {_conn, _status, body, _} = read_response(conn, 3)
      assert body == "head"

      refute_receive {:upstream_hit, _}, 300
    end
  end

  # H2-10 in docs/PROXY_SECURITY_REVIEW.md: a stream held for its body is a
  # stream in flight, and counts against the tenant's stream budget from the
  # moment it is held, not from the moment it is forwarded.
  describe "a stream held for its body and the stream budget (integration)" do
    @describetag :integration

    setup do
      port = start_upstream()
      tenant = create_tenant()
      create_mock(tenant, "POST /held", body_mock_conditions("/held", "needle"), "body")
      allow_body_matching(tenant, 1_024)

      %{tenant: tenant, authority: "127.0.0.1:#{port}"}
    end

    test "holds one slot while it waits, released when a mock answers it", ctx do
      body = ~s({"kind":"needle"})
      conn = connect(ctx.tenant.id)
      conn = send_head(conn, 1, post_headers(ctx.authority, "/held"), byte_size(body))

      assert_eventually(fn -> assert active_streams(ctx.tenant) == 1 end)

      :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x1, 1, body))
      {_conn, "200", "body", _} = read_response(conn, 1)

      assert_eventually(fn -> assert active_streams(ctx.tenant) == 0 end)
      refute_receive {:upstream_hit, _}, 300
    end

    test "keeps that one slot when it is forwarded, released when the exchange ends", ctx do
      body = ~s({"kind":"other"})
      conn = connect(ctx.tenant.id)
      conn = send_head(conn, 1, post_headers(ctx.authority, "/held"), byte_size(body))

      assert_eventually(fn -> assert active_streams(ctx.tenant) == 1 end)

      :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x1, 1, body))
      {_conn, "200", _upstream_body, _} = read_response(conn, 1)
      assert_receive {:upstream_hit, %{body: ^body}}, 2_000

      # Claimed twice and released once, it would rest at 1.
      assert_eventually(fn -> assert active_streams(ctx.tenant) == 0 end)
    end

    test "releases its slot when the client resets it", ctx do
      conn = connect(ctx.tenant.id)
      conn = send_head(conn, 1, post_headers(ctx.authority, "/held"), 16)

      assert_eventually(fn -> assert active_streams(ctx.tenant) == 1 end)

      # RST_STREAM(CANCEL)
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0x0, 1, <<8::32>>))

      assert_eventually(fn -> assert active_streams(ctx.tenant) == 0 end)
    end

    test "is refused, not held, when the tenant's budget is spent", ctx do
      spend_budget(ctx.tenant)

      conn = connect(ctx.tenant.id)
      conn = send_head(conn, 1, post_headers(ctx.authority, "/held"), 16)

      # RST_STREAM(REFUSED_STREAM)
      assert {{:rst_stream, 1, 7}, _conn} = recv_content_frame(conn)
    end
  end

  # HEADERS without END_STREAM and no DATA: the stream is left waiting for
  # its body.
  defp send_head(conn, sid, headers, content_length) do
    headers = headers ++ [{"content-length", Integer.to_string(content_length)}]
    {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, headers)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x1, 0x4, sid, block))
    %{conn | hpack: hpack}
  end

  defp active_streams(%{id: tenant_id}) do
    {active, _budget} = StreamBudget.get_budget(tenant_id)
    active
  end

  # Claims from the test process until the budget refuses. The budget's
  # janitor gives the slots back when this process exits.
  defp spend_budget(%{id: tenant_id} = tenant) do
    case StreamBudget.claim_stream(tenant_id) do
      :ok -> spend_budget(tenant)
      {:error, :budget_exhausted} -> :ok
    end
  end
end
