defmodule AlterneraProxy.Mcp.MockScriptStarterToolTest do
  @moduledoc """
  `get_test` and `create_test_from_exchange` return a mock without a
  script with `response_script_starter`, the mock editor's *Convert to
  script* (`Testing.MockScriptStarter`), built from the test as the caller
  sees it: a body masking changed is left out of the script.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.Testing.Test

  setup do
    tenant =
      create_tenant(%{
        mask_headers: [],
        mask_query_params: [],
        mask_body_patterns: ["\"token\":\\s*\"[^\"]*\""]
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  defp run(action, args, actor, tenant) do
    TestingTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp exchange(tenant, body) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: body,
      response_content_type: "application/json",
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "a mock from an exchange comes with its answer as a script; a spy without", %{
    tenant: tenant
  } do
    exchange = exchange(tenant, ~s({"id": 123, "name": "Ann"}))
    actor = AlterneraProxy.SystemActor.new()

    assert {:ok, mock} =
             run(
               :create_test_from_exchange,
               %{exchange_id: exchange.id, type: "mock"},
               actor,
               tenant
             )

    assert mock.response_script_starter =~ ~s(body = json.encode(obj()
    assert mock.response_script_starter =~ ~s("name", "Ann")
    assert mock.note =~ "save response_script_starter as response_script"

    assert {:ok, spy} =
             run(
               :create_test_from_exchange,
               %{exchange_id: exchange.id, type: "spy"},
               actor,
               tenant
             )

    refute Map.has_key?(spy, :response_script_starter)
  end

  test "a body masking changed is left out of the script, and a scripted mock gets none", %{
    tenant: tenant
  } do
    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "user",
        type: :mock,
        host_pattern: "api.example.com",
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"id": 1, "token": "t0p-secret"})
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    viewer = member_with_key(tenant, :test_admin)
    assert {:ok, shown} = run(:get_test, %{test_id: mock.id}, viewer, tenant)
    refute shown.response_text_body =~ "t0p-secret"
    refute shown.response_script_starter =~ "t0p-secret"
    assert shown.response_script_starter =~ "-- body: the stored body is sent"

    scripted =
      mock
      |> Ash.Changeset.for_update(:update, %{response_script: "return res.body"})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

    assert {:ok, shown} = run(:get_test, %{test_id: scripted.id}, viewer, tenant)
    refute Map.has_key?(shown, :response_script_starter)
  end
end
