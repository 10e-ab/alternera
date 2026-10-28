defmodule AlterneraProxy.Testing.CreateFromExchangeTerminationTest do
  @moduledoc """
  Feature 038 (FR-010): no surface builds a test from an exchange that was
  never delivered — an aborted 200 with 0 bytes must not become "the endpoint
  now returns nothing". Covers the Ash action (behind the UI and the JSON:API),
  the MCP tool, and both `AutoMockCreator` paths (DB row and in-memory view).
  A NULL termination is a pre-feature row and stays adoptable.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Testing.AutoMockCreator
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestFromExchange

  setup do
    %{tenant: create_tenant()}
  end

  defp create_exchange(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{
        "host" => "api.example.com",
        "ALTERNERA-PROXY-TEST-ID" => "session-1"
      },
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice"}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @aborted %{
    termination: :client_aborted,
    termination_phase: :awaiting_response_head,
    termination_reason: :inbound_closed,
    response_text_body: nil,
    response_body_size: 0
  }

  describe "TestFromExchange.completed?/1" do
    test "nil and nil are adoptable, the abort kinds are not" do
      assert TestFromExchange.completed?(%{termination: nil})
      assert TestFromExchange.completed?(%{termination: nil})
      assert TestFromExchange.completed?(%{})
      refute TestFromExchange.completed?(%{termination: :client_aborted})
      refute TestFromExchange.completed?(%{termination: :upstream_aborted})
      refute TestFromExchange.completed?(%{termination: :proxy_error})
    end

    test "the refusal names the termination and the phase" do
      assert TestFromExchange.not_completed_message(%{
               termination: :client_aborted,
               termination_phase: :awaiting_response_head
             }) == "Exchange did not complete (client_aborted, awaiting_response_head)"
    end
  end

  describe "Test.create_from_exchange (UI + JSON:API)" do
    test "refuses a terminated exchange", %{tenant: tenant} do
      exchange = create_exchange(tenant, @aborted)

      assert {:error, error} =
               Test
               |> Ash.Changeset.for_create(
                 :create_from_exchange,
                 %{exchange_id: exchange.id, type: :mock},
                 tenant: tenant.id,
                 authorize?: false
               )
               |> Ash.create(authorize?: false, tenant: tenant.id)

      assert Exception.message(error) =~
               "did not complete (client_aborted, awaiting_response_head)"
    end

    test "still accepts a pre-feature (NULL termination) exchange", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{})

      assert {:ok, %Test{}} =
               Test
               |> Ash.Changeset.for_create(
                 :create_from_exchange,
                 %{exchange_id: exchange.id, type: :mock},
                 tenant: tenant.id,
                 authorize?: false
               )
               |> Ash.create(authorize?: false, tenant: tenant.id)
    end
  end

  describe "MCP create_test_from_exchange" do
    defp run_tool(action, args, tenant_id) do
      TestingTools
      |> Ash.ActionInput.for_action(action, args,
        actor: AlterneraProxy.SystemActor.new(),
        tenant: tenant_id
      )
      |> Ash.run_action()
    end

    test "refuses a terminated exchange", %{tenant: tenant} do
      exchange = create_exchange(tenant, @aborted)

      assert {:error, error} =
               run_tool(
                 :create_test_from_exchange,
                 %{exchange_id: exchange.id, type: "mock"},
                 tenant.id
               )

      assert inspect(error) =~ "did not complete"
    end

    test "accepts a delivered exchange", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{termination: nil})

      assert {:ok, _} =
               run_tool(
                 :create_test_from_exchange,
                 %{exchange_id: exchange.id, type: "mock"},
                 tenant.id
               )
    end
  end

  describe "AutoMockCreator" do
    test "create_test/4 refuses a terminated row", %{tenant: tenant} do
      exchange = create_exchange(tenant, @aborted)

      assert {:error, :not_completed} =
               AutoMockCreator.create_test(exchange.id, "session-1", tenant.id)
    end

    test "create_test_from_view/4 refuses a terminated in-memory view", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{})
      view = exchange |> Map.from_struct() |> Map.put(:termination, :upstream_aborted)

      assert {:error, :not_completed} =
               AutoMockCreator.create_test_from_view(view, "session-1", tenant.id)
    end

    test "both paths still accept a delivered / pre-feature exchange", %{tenant: tenant} do
      exchange = create_exchange(tenant, %{})
      assert {:ok, %Test{}} = AutoMockCreator.create_test(exchange.id, "session-a", tenant.id)

      view = exchange |> Map.from_struct() |> Map.put(:termination, nil)
      assert {:ok, %Test{}} = AutoMockCreator.create_test_from_view(view, "session-b", tenant.id)
    end
  end

  # The UPDATE path needs the same gate as create, and for a sharper reason:
  # create refuses and leaves nothing behind, while an ungated update
  # OVERWRITES a working mock with the aborted exchange's short body. The
  # `truncated_response?/1` guard already there does not cover this — it reads
  # `response_is_truncated`, which is about the CAPTURE limit, not about who
  # ended the exchange.
  describe "AutoMockCreator update (ALTERNERA-PROXY-TEST-UPDATE)" do
    setup %{tenant: tenant} do
      exchange = create_exchange(tenant, %{})
      {:ok, test} = AutoMockCreator.create_test(exchange.id, "session-upd", tenant.id)
      %{good_body: test.response_text_body}
    end

    test "update_mock/4 refuses a terminated row and keeps the mock body", %{
      tenant: tenant,
      good_body: good_body
    } do
      aborted = create_exchange(tenant, Map.merge(@aborted, %{response_text_body: "trunc"}))

      assert {:error, :not_completed} =
               AutoMockCreator.update_mock(aborted.id, "session-upd", tenant.id)

      assert [%Test{response_text_body: ^good_body}] = tests_for(tenant, "session-upd")
    end

    test "update_mock_from_view/4 refuses a terminated in-memory view", %{
      tenant: tenant,
      good_body: good_body
    } do
      exchange = create_exchange(tenant, %{response_text_body: "trunc"})

      view =
        exchange
        |> Map.from_struct()
        |> Map.put(:termination, :upstream_aborted)
        |> Map.put(:termination_phase, :response_body)
        |> Map.put(:termination_reason, :upstream_closed)

      assert {:error, :not_completed} =
               AutoMockCreator.update_mock_from_view(view, "session-upd", tenant.id)

      assert [%Test{response_text_body: ^good_body}] = tests_for(tenant, "session-upd")
    end

    test "a delivered exchange still updates the mock", %{tenant: tenant, good_body: good_body} do
      fresh =
        create_exchange(tenant, %{
          termination: nil,
          response_text_body: ~s({"name":"Bob"})
        })

      assert {:ok, _} = AutoMockCreator.update_mock(fresh.id, "session-upd", tenant.id)

      assert [%Test{response_text_body: updated}] = tests_for(tenant, "session-upd")
      refute updated == good_body
      assert updated =~ "Bob"
    end
  end

  # `test_id` is a CONDITION on the test, not an attribute — and each of these
  # cases has exactly one test in its tenant, so read them all.
  defp tests_for(tenant, _test_id) do
    Ash.read!(Test, authorize?: false, tenant: tenant.id)
  end
end
