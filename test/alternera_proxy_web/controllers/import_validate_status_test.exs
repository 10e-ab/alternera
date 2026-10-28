defmodule AlterneraProxyWeb.ImportValidateStatusTest do
  @moduledoc """
  `POST /api/tenants/:id/import/validate` answered 200 with `valid: false`
  in the body, so a caller checking the status alone applied a broken file.
  An invalid preview now answers 422 and still carries the preview.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    key = create_api_key(user, tenant)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")

    %{conn: conn, tenant: tenant}
  end

  test "an invalid file answers 422 with the preview", %{conn: conn, tenant: tenant} do
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "type" => "mock"
      })

    # Every other refusal is logged; this one left no trace. The test env
    # mutes Logger, so the level is raised for the controller alone.
    Logger.put_module_level(AlterneraProxyWeb.ImportController, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.ImportController) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        conn = post(conn, "/api/tenants/#{tenant.id}/import/validate", %{"data" => yaml})
        send(self(), {:response, json_response(conn, 422)})
      end)

    assert_received {:response, %{"data" => %{"valid" => false, "errors" => [error]}}}
    assert error =~ "missing required field: name"
    assert log =~ "Import refused for tenant #{tenant.id}"
    assert log =~ "missing required field: name"
  end

  test "a valid file answers 200", %{conn: conn, tenant: tenant} do
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "name" => "Named",
        "type" => "mock"
      })

    conn = post(conn, "/api/tenants/#{tenant.id}/import/validate", %{"data" => yaml})
    assert %{"data" => %{"valid" => true}} = json_response(conn, 200)
  end
end
