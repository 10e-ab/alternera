defmodule AlterneraProxy.Testing.MockStatusCodeTest do
  @moduledoc """
  A mock answers with a final status, 200..599 (`Validations.StatusCode`).
  A 1xx is interim — a mock serving one as its answer left the client
  waiting — and a recorded WebSocket handshake (101) is how one used to get
  in. Covers the resource, every create-from-exchange surface, auto mode,
  the importer and the migration that disabled stored ones.
  """
  # async: false — raises three modules' log level globally (`Logger.put_module_level/2`).
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  require Ash.Query

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.AutoMockCreator
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestFromExchange

  Code.require_file("priv/repo/migrations/20261024120000_disable_mocks_with_interim_status.exs")
  @migration AlterneraProxy.Repo.Migrations.DisableMocksWithInterimStatus

  # Log lines are asserted below; the rest stay out of the test output.
  @moduletag :capture_log

  # The test env logs at `:none`; these tests read the lines of three
  # modules, raised per module so no other test's output changes.
  @logging [AlterneraProxy.Testing.Validations.StatusCode, AutoMockCreator, @migration]

  setup do
    Logger.put_module_level(@logging, :info)
    on_exit(fn -> Logger.delete_module_level(@logging) end)

    %{tenant: create_tenant()}
  end

  defp create_test(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{tenant_id: tenant.id, name: "Mock", type: :mock, status_code: 200},
        attrs
      ),
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp update_test(test, attrs) do
    test
    |> Ash.Changeset.for_update(:update, attrs, tenant: test.tenant_id, authorize?: false)
    |> Ash.update(authorize?: false, tenant: test.tenant_id)
  end

  # A row stored before the check existed: written past the resource.
  defp store_status(test, status, enabled \\ true) do
    Repo.query!("UPDATE tests SET status_code = $1, enabled = $2 WHERE id = $3", [
      status,
      enabled,
      Ecto.UUID.dump!(test.id)
    ])

    Ash.get!(Test, test.id, authorize?: false, tenant: test.tenant_id)
  end

  defp websocket_handshake(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://ws.example.com/socket",
      status_code: 101,
      request_headers: %{
        "host" => "ws.example.com",
        "upgrade" => "websocket",
        "ALTERNERA-PROXY-TEST-ID" => "ws-session"
      },
      response_headers: %{"upgrade" => "websocket", "connection" => "Upgrade"},
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp tests_of(tenant), do: Ash.read!(Test, authorize?: false, tenant: tenant.id)

  defp status_error?(error), do: Exception.message(error) =~ "must be a final status, 200..599"

  describe "the resource" do
    test "refuses a mock with a 1xx or an out-of-range status", %{tenant: tenant} do
      for status <- [100, 101, 103, 199, 600, 999] do
        log =
          capture_log(fn -> assert {:error, _} = create_test(tenant, %{status_code: status}) end)

        assert log =~ "Refused mock status code #{status}"
      end

      assert {:error, error} = create_test(tenant, %{status_code: 101})
      assert status_error?(error)
    end

    test "accepts 200 through 599", %{tenant: tenant} do
      for status <- [200, 204, 304, 404, 599] do
        assert {:ok, %Test{status_code: ^status}} = create_test(tenant, %{status_code: status})
      end
    end

    test "an update to a 1xx is refused", %{tenant: tenant} do
      {:ok, test} = create_test(tenant, %{})
      assert {:error, error} = update_test(test, %{status_code: 101})
      assert status_error?(error)
    end

    test "a spy keeps whatever status it recorded", %{tenant: tenant} do
      assert {:ok, %Test{status_code: 101}} =
               create_test(tenant, %{type: :spy, status_code: 101})
    end

    test "a spy holding a 1xx cannot become a mock", %{tenant: tenant} do
      {:ok, spy} = create_test(tenant, %{type: :spy, status_code: 101})
      assert {:error, error} = update_test(spy, %{type: :mock})
      assert status_error?(error)
    end
  end

  describe "a mock stored with a 1xx before the check" do
    setup %{tenant: tenant} do
      {:ok, test} = create_test(tenant, %{})
      %{old: store_status(test, 101)}
    end

    test "can still be renamed, re-prioritised and disabled", %{old: old} do
      assert {:ok, renamed} = update_test(old, %{name: "Renamed", priority: 5})
      assert {:ok, %Test{enabled: false}} = update_test(renamed, %{enabled: false})
    end

    test "can be saved with its status sent back unchanged, as the editor does", %{old: old} do
      assert {:ok, %Test{name: "Saved"}} = update_test(old, %{name: "Saved", status_code: 101})
    end

    test "is enabled again only with a final status", %{old: old} do
      {:ok, disabled} = update_test(old, %{enabled: false})

      assert {:error, error} = update_test(disabled, %{enabled: true})
      assert status_error?(error)

      assert {:ok, %Test{enabled: true, status_code: 200}} =
               update_test(disabled, %{enabled: true, status_code: 200})
    end
  end

  # The tests tree's bulk enable/disable: `Ash.bulk_update/4` with
  # `strategy: :stream` on rows read with that view's narrow select.
  describe "the bulk enable of the tests tree" do
    setup %{tenant: tenant} do
      {:ok, test} = create_test(tenant, %{})
      store_status(test, 101, false)

      rows =
        Test
        |> Ash.Query.select([:id, :type, :enabled, :status_code])
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      %{rows: rows}
    end

    defp bulk(rows, tenant, enabled) do
      Ash.bulk_update(rows, :update, %{enabled: enabled},
        authorize?: false,
        tenant: tenant.id,
        strategy: :stream,
        return_errors?: true
      )
    end

    test "refuses to enable a stored 1xx mock", %{rows: rows, tenant: tenant} do
      assert %Ash.BulkResult{error_count: 1, errors: [error]} = bulk(rows, tenant, true)
      assert status_error?(error)
      assert [%Test{enabled: false}] = tests_of(tenant)
    end

    test "still disables one", %{tenant: tenant} do
      {:ok, test} = create_test(tenant, %{name: "on"})
      store_status(test, 101, true)

      rows =
        Test
        |> Ash.Query.filter(id == ^test.id)
        |> Ash.Query.select([:id, :type, :enabled, :status_code])
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert %Ash.BulkResult{error_count: 0} = bulk(rows, tenant, false)
    end
  end

  describe "creating a mock from a recorded WebSocket handshake" do
    test "the Ash action refuses it and says why", %{tenant: tenant} do
      exchange = websocket_handshake(tenant)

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
               "Exchange answered 101, not a final status (200..599); a mock cannot serve it"

      assert tests_of(tenant) == []
    end

    test "the Ash action still builds a spy from it", %{tenant: tenant} do
      exchange = websocket_handshake(tenant)

      assert {:ok, %Test{type: :spy, status_code: 101}} =
               Test
               |> Ash.Changeset.for_create(
                 :create_from_exchange,
                 %{exchange_id: exchange.id, type: :spy},
                 tenant: tenant.id,
                 authorize?: false
               )
               |> Ash.create(authorize?: false, tenant: tenant.id)
    end

    test "the MCP tool refuses it with the same message", %{tenant: tenant} do
      exchange = websocket_handshake(tenant)

      assert {:error, error} =
               TestingTools
               |> Ash.ActionInput.for_action(
                 :create_test_from_exchange,
                 %{exchange_id: exchange.id, type: "mock"},
                 actor: AlterneraProxy.SystemActor.new(),
                 tenant: tenant.id
               )
               |> Ash.run_action()

      assert inspect(error) =~ "Exchange answered 101, not a final status"
      assert tests_of(tenant) == []
    end

    test "mockable_status?/1 reads the recorded status" do
      assert TestFromExchange.mockable_status?(%{status_code: 200})
      assert TestFromExchange.mockable_status?(%{status_code: 599})
      refute TestFromExchange.mockable_status?(%{status_code: 101})
      refute TestFromExchange.mockable_status?(%{status_code: 600})
      refute TestFromExchange.mockable_status?(%{status_code: nil})
      refute TestFromExchange.mockable_status?(%{})
    end
  end

  describe "auto mode (ALTERNERA-PROXY-TEST-CREATE/UPDATE)" do
    test "create skips a handshake with a log line", %{tenant: tenant} do
      exchange = websocket_handshake(tenant)

      log =
        capture_log([level: :info], fn ->
          assert {:skipped, :not_final_status} =
                   AutoMockCreator.create_test(exchange.id, "ws-session", tenant.id)
        end)

      assert log =~ "Skipping mock from exchange #{exchange.id}: Exchange answered 101"
      assert tests_of(tenant) == []
    end

    test "create still records a spy from a handshake", %{tenant: tenant} do
      exchange = websocket_handshake(tenant)

      assert {:ok, %Test{type: :spy}} =
               AutoMockCreator.create_test(exchange.id, "ws-session", tenant.id, types: [:spy])
    end

    test "update keeps the existing mock instead of storing a 101", %{tenant: tenant} do
      good = websocket_handshake(tenant, %{status_code: 200, response_text_body: "ok"})
      {:ok, mock} = AutoMockCreator.create_test(good.id, "ws-session", tenant.id)

      handshake = websocket_handshake(tenant)

      log =
        capture_log([level: :info], fn ->
          assert {:skipped, :not_final_status} =
                   AutoMockCreator.update_mock(handshake.id, "ws-session", tenant.id)
        end)

      assert log =~ "Not updating mock #{mock.id}"
      assert [%Test{status_code: 200}] = tests_of(tenant)
    end
  end

  describe "the importer" do
    setup %{tenant: tenant} do
      {:ok, test} = create_test(tenant, %{name: "Handshake mock"})

      yaml =
        test
        |> Exporter.export_test()
        |> put_in(["response", "status_code"], 101)
        |> Exporter.to_yaml()

      Ash.destroy!(test, authorize?: false, tenant: tenant.id)
      %{yaml: yaml}
    end

    test "the preview names the refused mock", %{yaml: yaml, tenant: tenant} do
      assert {:ok, preview} = Importer.validate(yaml, tenant.id)

      refute preview.valid

      assert Enum.any?(
               preview.errors,
               &(&1 =~ ~s(Test "Handshake mock": status 101 is not a final status))
             )
    end

    test "Results lists it as failed with the reason", %{yaml: yaml, tenant: tenant} do
      capture_log(fn ->
        assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
        assert results.tests.failed == 1
        assert [error] = results.tests.errors
        assert error =~ "Handshake mock: "
        assert error =~ "must be a final status, 200..599"
      end)

      assert tests_of(tenant) == []
    end
  end

  # The preview reads the write as each mode makes it, against a mock stored
  # with a 101 before the check: the same writes `Validations.StatusCode`
  # refuses at apply time.
  describe "the importer, over a stored 1xx mock" do
    setup %{tenant: tenant} do
      {:ok, test} = create_test(tenant, %{name: "Old handshake"})
      old = store_status(test, 101, false)

      %{old: old, export: Exporter.export_test(old)}
    end

    defp preview_errors(document, tenant, mode) do
      {:ok, preview} = Importer.validate(Exporter.to_yaml(document), tenant.id, mode: mode)
      Enum.filter(preview.errors, &(&1 =~ "not a final status"))
    end

    test "Create only skips it, whatever the file says", %{export: export, tenant: tenant} do
      document = export |> put_in(["response", "status_code"], 102) |> Map.put("enabled", true)
      assert preview_errors(document, tenant, :create_only) == []
    end

    test "re-importing it unchanged and disabled is not refused", %{
      export: export,
      tenant: tenant
    } do
      assert preview_errors(export, tenant, :update_existing) == []
      assert preview_errors(export, tenant, :overwrite_all) == []
    end

    test "an import that enables it is refused", %{export: export, tenant: tenant} do
      assert [_] = preview_errors(Map.put(export, "enabled", true), tenant, :update_existing)
      # Overwrite fills an unstated `enabled` with true.
      assert [_] = preview_errors(Map.delete(export, "enabled"), tenant, :overwrite_all)
    end
  end

  describe "the migration" do
    test "disables enabled mocks with a non-final status, leaving the rest", %{tenant: tenant} do
      {:ok, bad} = create_test(tenant, %{name: "bad"})
      bad = store_status(bad, 101)
      {:ok, good} = create_test(tenant, %{name: "good"})
      {:ok, spy} = create_test(tenant, %{name: "spy", type: :spy, status_code: 101})

      log =
        capture_log(fn ->
          assert 1 == @migration.disable(Repo)
        end)

      assert log =~ "disabled mock #{bad.id} answering 101"

      enabled = Map.new(tests_of(tenant), &{&1.id, &1.enabled})
      assert enabled == %{bad.id => false, good.id => true, spy.id => true}
    end
  end
end
