defmodule ReactiveProxy.Proxy.Streaming.H2HolderCodecDispatchTest do
  @moduledoc """
  Rule/mock dispatch parity for `H2HolderCodec` (feature 024, T008–T012).

  Two layers of coverage:

    * **Unit tests** (run by default) — the pure dispatch glue
      (`build_rule_request/2`, `run_test_executor/3`).

    * **Integration tests** (tagged `:integration`) — drive
      `handle_connection/2` end to end over a loopback socket pair against a
      real Bandit upstream with DB-backed mocks and rules, verifying that:

        1. A URL/header-only mock fires before upstream is contacted.
        2. A header-mutation rule is applied before forwarding (the upstream
           sees the mutated header).
        3. A body-matcher mock fires after the inspection buffer fills.
        4. Rule + mock combination: the rule's mutation is the input the mock
           matches against.
        5. Over-cap body: body matchers skip, URL-only mocks still fire.

  The upstream is a plug that reports every request it receives back to the
  test process, so "the mock fired before upstream was contacted" is asserted
  positively (`refute_receive {:upstream_hit, _}`) rather than inferred from
  a response body that a working upstream could also have produced.

  Async, with `@moduletag :use_traffic_repo`: `H2TestClient` starts the codec
  with the test's `$callers`, so the codec and what it starts reach the
  test's private sandbox connections.

  The H2 client lives in `ReactiveProxy.H2TestClient`; this file is its first
  consumer.
  """

  use ReactiveProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import ReactiveProxy.H2TestClient
  import ReactiveProxy.RoutingRuleFactory, only: [insert_routing_rule: 1]
  import ReactiveProxy.TestHelpers, only: [create_tenant: 0]

  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Proxy.Streaming.H2HolderCodec
  alias ReactiveProxy.RoutingRules.RuleEvaluator
  alias ReactiveProxy.Testing.{Test, TestMatcher}

  describe "rule_request shape (unit)" do
    test "build_rule_request/2 constructs a proxy-rule request from decoded H2 headers" do
      decoded = [
        {":method", "POST"},
        {":scheme", "https"},
        {":authority", "api.example.com:8443"},
        {":path", "/v1/items?id=42&tag=x"},
        {"x-tenant", "acme"},
        {"content-type", "application/json"}
      ]

      state = %{tenant_id: "tenant-A", client_ip: "203.0.113.5"}

      req = H2HolderCodec.build_rule_request(state, decoded)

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

    test "build_rule_request/2 defaults port from scheme when :authority omits port" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "api.example.com"},
        {":path", "/"}
      ]

      req = H2HolderCodec.build_rule_request(%{tenant_id: "t", client_ip: nil}, decoded)
      assert req.port == 443

      http_decoded =
        decoded
        |> List.keyreplace(":scheme", 0, {":scheme", "http"})

      req2 = H2HolderCodec.build_rule_request(%{tenant_id: "t", client_ip: nil}, http_decoded)
      assert req2.port == 80
    end

    test "run_test_executor/3 returns :no_mock when tenant_id is nil (no DB lookup)" do
      # Nil-tenant short-circuit — the codec exits without ever calling
      # TestExecutor or the rule engine. Preserves the 'no tenant configured'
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
        |> Plug.Conn.get_req_header("x-injected-by-rule")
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

  defp create_header_rule(tenant, header, value) do
    rule =
      insert_routing_rule(%{
        tenant_id: tenant.id,
        name: "inject #{header}",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: false,
        request_transformations: [%{"type" => "headers", "add" => %{header => value}}]
      })

    RoutingRuleEngine.clear_cache(tenant.id)
    RuleEvaluator.invalidate_host_rules_cache(tenant.id)
    RuleEvaluator.invalidate_eval_mode_cache(tenant.id)
    rule
  end

  # Phase B (inspection buffering, and therefore body-condition matching) only
  # engages when the codec is handed a streaming decision that asks for a
  # buffer. Production threads this in from `PathSelector`; the other H2 codec
  # tests leave it nil, which is why none of them defer.
  defp inspecting(cap_bytes) do
    [
      streaming_decision: %{
        codec: :h2,
        transport: :tcp,
        inspection_buffer: :allocate,
        inspection_cap_bytes: cap_bytes
      }
    ]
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
          [{"reactive-proxy-test-id", "update-me"}, {"reactive-proxy-test-update", "mock"}]

      conn = connect(tenant.id)
      conn = send_request(conn, 1, update_headers)
      {_conn, status, body, _} = read_response(conn, 1)

      assert status == "200"
      assert body == "upstream:MISSING", "expected the upstream's answer, got #{inspect(body)}"
      assert_receive {:upstream_hit, %{path: "/mocked"}}, 2_000
    end

    test "header-mutation rule applied before forwarding (upstream sees the mutated header)" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      create_header_rule(tenant, "x-injected-by-rule", "yes")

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
      assert {"x-injected-by-rule", "yes"} in hit.headers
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

      conn = connect(tenant.id, inspecting(1_024))
      conn = send_request(conn, 1, post_headers(authority, "/body-match"), body)
      {_conn, status, resp_body, _} = read_response(conn, 1)

      # The mock cannot match at HEADERS time (the body is still empty there),
      # so this only passes if the codec deferred the stream, buffered the
      # DATA frame and re-ran matching at END_STREAM.
      assert status == "200"
      assert resp_body == "served-by-body-mock"
      refute_receive {:upstream_hit, _}, 300
    end

    test "rule + mock combination: the mock matches the rule-mutated headers" do
      port = start_upstream()
      tenant = create_tenant()
      authority = "127.0.0.1:#{port}"

      create_header_rule(tenant, "x-injected-by-rule", "yes")

      # Keyed to a header the CLIENT never sends — only the rule produces it.
      create_mock(
        tenant,
        "GET /rule-then-mock",
        %{
          "1" => %{
            "type" => "path",
            "pattern" => "/rule-then-mock",
            "operator" => "equals",
            "enabled" => true
          },
          "2" => %{
            "type" => "header",
            "field" => "x-injected-by-rule",
            "value" => "yes",
            "operator" => "equals",
            "enabled" => true
          }
        },
        "served-after-rule"
      )

      conn = connect(tenant.id)
      conn = send_request(conn, 1, get_headers(authority, "/rule-then-mock"))
      {_conn, status, body, _} = read_response(conn, 1)

      # Ordering: rules run first, and their output is what mock matching sees.
      # Were it the other way round the mock would never match and the request
      # would go upstream.
      assert status == "200"
      assert body == "served-after-rule"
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

      conn = connect(tenant.id, inspecting(cap))

      # A body that declares more than the cap is never buffered, so the body
      # condition is evaluated against <<>> at HEADERS time and cannot match —
      # even though the payload does contain the needle.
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
  end
end
