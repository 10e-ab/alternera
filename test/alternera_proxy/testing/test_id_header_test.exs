defmodule AlterneraProxy.Testing.TestIdHeaderTest do
  @moduledoc """
  Covers the ALTERNERA-PROXY-TEST-ID rules shared by every "create a test from an
  exchange" surface: adopt the id the recorded request already carried (whatever
  casing it used) instead of minting one nothing sends, and never let the map end
  up with the same header twice.

  Two of the four create-from-exchange surfaces are covered here: the
  `create_from_exchange` action (JSON:API) and the separate MCP tool. The monitor
  and Search LiveViews have their own tests.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.HeaderUtils
  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestIdHeader

  doctest AlterneraProxy.Testing.TestIdHeader

  @header "ALTERNERA-PROXY-TEST-ID"

  describe "resolve/1" do
    test "adopts the id the request carried, whatever the casing" do
      assert TestIdHeader.resolve(%{@header => "abc"}) == "abc"
      assert TestIdHeader.resolve(%{"alternera-proxy-test-id" => "abc"}) == "abc"
      assert TestIdHeader.resolve(%{"Alternera-Proxy-Test-Id" => "abc"}) == "abc"
      assert TestIdHeader.resolve([{"aLtErNeRa-pRoXy-TeSt-Id", "abc"}]) == "abc"
    end

    test "takes the value verbatim, whitespace included" do
      # The same string becomes the condition value AND stays on the stored
      # request; ConditionEvaluator compares header values byte-for-byte, so
      # trimming one side would leave the test unable to match its own request.
      assert TestIdHeader.resolve(%{@header => "  abc  "}) == "  abc  "
    end

    test "generates an id when the header is absent, blank or the map is nil" do
      generated = TestIdHeader.resolve(%{"host" => "api.example.com"})
      assert {:ok, _} = Ecto.UUID.cast(generated)

      assert TestIdHeader.resolve(%{@header => "   "}) != ""
      assert {:ok, _} = Ecto.UUID.cast(TestIdHeader.resolve(%{@header => "   "}))
      assert {:ok, _} = Ecto.UUID.cast(TestIdHeader.resolve(nil))
    end
  end

  describe "put/2" do
    test "writes under the existing key instead of adding a second spelling" do
      headers = TestIdHeader.put(%{"alternera-proxy-test-id" => "old", "host" => "x"}, "new")

      assert headers == %{"alternera-proxy-test-id" => "new", "host" => "x"}
    end

    test "uses the canonical name when the header is absent" do
      assert TestIdHeader.put(%{"host" => "x"}, "new") == %{@header => "new", "host" => "x"}
      assert TestIdHeader.put(nil, "new") == %{@header => "new"}
    end

    test "leaves the recorded header untouched when it already carries the id" do
      # These headers are the request the test was built from, so an adopted id
      # must not rewrite them — not even to recase.
      recorded = %{"Alternera-Proxy-Test-Id" => "  cart-42  ", "host" => "x"}

      assert TestIdHeader.put(recorded, TestIdHeader.resolve(recorded)) == recorded
    end

    test "collapses a header already stored under two spellings" do
      # The state the old Map.put/3 calls left behind: replacing only one of them
      # would leave a stale id that a replay then sends alongside the new one.
      duplicated = %{@header => "old", "alternera-proxy-test-id" => "old", "host" => "x"}

      collapsed = TestIdHeader.put(duplicated, "new")

      assert map_size(collapsed) == 2
      assert collapsed["host"] == "x"
      assert Map.values(collapsed) |> Enum.sort() == ["new", "x"]
    end

    test "overwrites a blank or disagreeing value, keeping its casing" do
      assert TestIdHeader.put(%{"alternera-proxy-test-id" => "   "}, "new") ==
               %{"alternera-proxy-test-id" => "new"}

      assert TestIdHeader.put(%{"alternera-proxy-test-id" => "old"}, "new") ==
               %{"alternera-proxy-test-id" => "new"}
    end
  end

  describe "resolve_for/2" do
    test "only mocks and spies are addressed by a test id" do
      headers = %{@header => "abc"}

      assert TestIdHeader.resolve_for(headers, :mock) == "abc"
      assert TestIdHeader.resolve_for(headers, :spy) == "abc"
      assert TestIdHeader.resolve_for(headers, :probe) == nil
    end
  end

  describe "test_id_header?/1" do
    test "matches any casing and nothing else" do
      assert TestIdHeader.test_id_header?("alternera-proxy-test-id")
      assert TestIdHeader.test_id_header?(@header)
      refute TestIdHeader.test_id_header?("ALTERNERA-PROXY-TEST-SEQ")
    end
  end

  describe "HeaderUtils.put_header_case_insensitive/3" do
    test "keeps the casing already in the map" do
      assert HeaderUtils.put_header_case_insensitive(
               %{"Content-Type" => "text/plain"},
               "content-type",
               "application/json"
             ) ==
               %{"Content-Type" => "application/json"}
    end

    test "falls back to the given name and handles nil" do
      assert HeaderUtils.put_header_case_insensitive(%{}, "X-A", "1") == %{"X-A" => "1"}
      assert HeaderUtils.put_header_case_insensitive(nil, "X-A", "1") == %{"X-A" => "1"}
    end
  end

  describe "create_from_exchange" do
    setup do
      tenant = create_tenant()
      %{tenant: tenant}
    end

    defp create_exchange(tenant, attrs) do
      defaults = %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://api.example.com/users/123",
        status_code: 200,
        request_headers: %{"host" => "api.example.com"},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok": true}),
        response_content_type: "application/json",
        response_time_us: 50_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      }

      AlterneraProxy.Proxy.HttpExchange
      |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    defp create_from_exchange(exchange, type, tenant) do
      Test
      |> Ash.Changeset.for_create(
        :create_from_exchange,
        %{exchange_id: exchange.id, type: type},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    defp test_id_condition(test) do
      Enum.find_value(Map.values(test.conditions || %{}), fn c ->
        if c["type"] == "header" and TestIdHeader.test_id_header?(c["field"] || ""),
          do: c["value"]
      end)
    end

    test "a spy is bound to a test id, like a mock", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{})

      spy = create_from_exchange(exchange, :spy, tenant)

      assert id = test_id_condition(spy)
      assert {:ok, _} = Ecto.UUID.cast(id)
      assert HeaderUtils.get_header_case_insensitive(spy.request_headers, @header) == id
    end

    test "mock and spy adopt the id the request already sent, case-insensitively", %{
      tenant: tenant
    } do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{"host" => "api.example.com", "alternera-proxy-test-id" => "cart-42"}
        })

      for type <- [:mock, :spy] do
        test_record = create_from_exchange(exchange, type, tenant)

        assert test_id_condition(test_record) == "cart-42"

        # Adopted, so the stored request keeps the client's own spelling and
        # carries the header exactly once.
        assert test_record.request_headers["alternera-proxy-test-id"] == "cart-42"
        refute Map.has_key?(test_record.request_headers, @header)
      end
    end

    test "a probe gets no test-id condition", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{})

      probe = create_from_exchange(exchange, :probe, tenant)

      assert probe.conditions == %{}
      refute Map.has_key?(probe.request_headers || %{}, @header)
    end
  end

  describe "the MCP create_test_from_exchange tool" do
    # A separate implementation from the `create_from_exchange` action — MCP does
    # not route through it, so the same rules have to hold here too.
    setup do
      %{tenant: create_tenant()}
    end

    defp run_mcp_create(exchange, type, tenant) do
      {:ok, result} =
        TestingTools
        |> Ash.ActionInput.for_action(
          :create_test_from_exchange,
          %{exchange_id: exchange.id, type: type},
          actor: AlterneraProxy.SystemActor.new(),
          tenant: tenant.id
        )
        |> Ash.run_action()

      # The tool returns a formatted map, so read the row back for the assertions.
      Ash.get!(Test, result.id, authorize?: false, tenant: tenant.id)
    end

    test "a spy is bound to a test id, like a mock", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{})

      spy = run_mcp_create(exchange, "spy", tenant)

      assert id = test_id_condition(spy)
      assert {:ok, _} = Ecto.UUID.cast(id)
      assert HeaderUtils.get_header_case_insensitive(spy.request_headers, @header) == id
    end

    test "mock and spy adopt the id the request already sent, case-insensitively", %{
      tenant: tenant
    } do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{"host" => "api.example.com", "Alternera-Proxy-Test-Id" => "cart-42"}
        })

      for type <- ["mock", "spy"] do
        test_record = run_mcp_create(exchange, type, tenant)

        assert test_id_condition(test_record) == "cart-42"
        assert test_record.request_headers["Alternera-Proxy-Test-Id"] == "cart-42"
        refute Map.has_key?(test_record.request_headers, @header)
      end
    end
  end

  describe "the MCP tool's check against the source exchange" do
    setup do
      %{tenant: create_tenant()}
    end

    defp mcp_result(exchange, type, tenant) do
      {:ok, result} =
        TestingTools
        |> Ash.ActionInput.for_action(
          :create_test_from_exchange,
          %{exchange_id: exchange.id, type: type},
          actor: AlterneraProxy.SystemActor.new(),
          tenant: tenant.id
        )
        |> Ash.run_action()

      result
    end

    test "a minted test id is named as the condition the exchange does not meet", %{
      tenant: tenant
    } do
      result = mcp_result(create_exchange(tenant, %{}), "mock", tenant)

      assert result.matches_source_exchange == false
      assert [%{type: "header", field: @header}] = result.mismatched_conditions
      assert result.warning =~ "test-id header condition"
      assert result.warning =~ "update_test"
    end

    test "an adopted test id matches the exchange, and there is no warning", %{tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{"host" => "api.example.com", "Alternera-Proxy-Test-Id" => "cart-42"}
        })

      result = mcp_result(exchange, "mock", tenant)

      assert result.matches_source_exchange == true
      refute Map.has_key?(result, :warning)
    end
  end

  describe "adopted?/1" do
    test "is true exactly when resolve/1 adopts rather than mints" do
      for headers <- [
            %{"alternera-proxy-test-id" => "cart-42"},
            %{"ALTERNERA-PROXY-TEST-ID" => "cart-42"},
            %{"Alternera-Proxy-Test-Id" => "  padded  "}
          ] do
        assert TestIdHeader.adopted?(headers)
        assert TestIdHeader.resolve(headers) == Map.values(headers) |> List.first()
      end
    end

    test "is false when the header is missing, blank or the map is nil" do
      for headers <- [%{"host" => "example.com"}, %{"alternera-proxy-test-id" => "   "}, %{}, nil] do
        refute TestIdHeader.adopted?(headers)
        assert {:ok, _uuid} = Ecto.UUID.cast(TestIdHeader.resolve(headers))
      end
    end
  end
end
