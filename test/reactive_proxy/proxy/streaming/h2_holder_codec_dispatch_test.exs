defmodule ReactiveProxy.Proxy.Streaming.H2HolderCodecDispatchTest do
  @moduledoc """
  Rule/mock dispatch parity test for `H2HolderCodec` (feature 024 T008).

  H2HolderCodec ships today with **plain forwarding only** — no
  rule/mock/inspection-buffer integration. T009–T011 port the dispatch
  capability from the older `Streaming.H2Codec` (1:1 codec). This file
  describes the contract that port must satisfy.

  Two layers of coverage:

    * **Unit tests** (run by default) — exercise the pure dispatch glue
      that T009 introduces (`build_rule_request/2`, `run_test_executor/3`).
      These FAIL initially because the helpers don't exist yet on
      `H2HolderCodec` — that is the intended TDD failure for T008.

    * **Integration tests** (tagged `:integration`, excluded from the
      default suite) — drive the codec end-to-end with a real Bandit
      upstream and DB-backed mocks/rules, verifying that:

        1. A URL/header-only mock fires before upstream is contacted.
        2. A header-mutation rule applied before forwarding (upstream
           sees the mutated header).
        3. A body-matcher mock fires after the inspection buffer fills.
        4. Rule + mock combination: the rule's mutation is the input
           the mock matches against.
        5. Over-cap body: body matchers skip, URL-only mock still fires.

      These tests pass after T009–T011 land and the streaming_*
      system tests in T012 validate the parity.

  See `specs/024-streaming-bridging/plan.md` § "Notes for /plan" item 4
  for the porting expectations.
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.H2HolderCodec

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

  describe "dispatch parity (integration)" do
    @describetag :integration

    test "URL/header-only mock fires before upstream is contacted" do
      flunk("T009 + T012: requires DB-backed mock + Bandit upstream harness")
    end

    test "header-mutation rule applied before forwarding (upstream sees mutated header)" do
      flunk("T010 + T012: requires DB-backed routing rule + Bandit echo upstream")
    end

    test "body-matcher mock fires after inspection buffer fills" do
      flunk("T011 + T012: requires DB-backed body-matcher mock + InspectionBuffer wiring")
    end

    test "rule + mock combination: mock matches the rule-mutated headers" do
      flunk("T009 + T010 + T012: dispatch ordering — rule first, then mock")
    end

    # Exception to the above: the request IDENTITY (scheme/authority/host/port
    # + Host header) reverts to what the client sent, so a mock authored
    # against the client-facing URL still fires behind a `rewrite_host` rule.
    # Covered by `h2_holder_codec_rule_rewrite_mock_test.exs`.

    test "over-cap body: body matcher skipped, URL-only mock still fires" do
      flunk("T011 + T012: requires InspectionBuffer over-cap dispatch")
    end
  end
end
