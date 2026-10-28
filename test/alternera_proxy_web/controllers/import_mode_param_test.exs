defmodule AlterneraProxyWeb.ImportModeParamTest do
  @moduledoc """
  `POST /api/tenants/:id/import/apply` treated any unknown `import_mode` as
  create_only and crashed when the field was missing. Unknown is now 400 and
  missing means create_only.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter

  setup %{conn: conn} do
    tenant = create_tenant()
    # `current_tenant_id` gives the user a tenant_admin membership (see
    # `TestHelpers.maybe_set_current_tenant/2`); the key's own role must
    # match it too — `ApiKeyInsufficientRole` judges the LOWER of the two,
    # and a default `:log_viewer` key would still be refused.
    user = create_user(%{current_tenant_id: tenant.id})
    key = create_api_key(user, tenant, %{role: :tenant_admin})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "name" => "Mode Test",
        "type" => "mock"
      })

    %{conn: conn, tenant: tenant, yaml: yaml}
  end

  test "an unknown mode answers 400", %{conn: conn, tenant: tenant, yaml: yaml} do
    conn =
      post(conn, "/api/tenants/#{tenant.id}/import/apply", %{
        "data" => yaml,
        "import_mode" => "replace"
      })

    assert %{"error" => error} = json_response(conn, 400)
    assert error =~ ~s(Unknown import_mode "replace")
  end

  test "a missing mode means create_only", %{conn: conn, tenant: tenant, yaml: yaml} do
    conn = post(conn, "/api/tenants/#{tenant.id}/import/apply", %{"data" => yaml})

    assert %{"data" => %{"results" => %{"tests" => %{"created" => 1}}}} =
             json_response(conn, 200)
  end
end
