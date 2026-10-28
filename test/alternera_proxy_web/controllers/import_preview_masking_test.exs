defmodule AlterneraProxyWeb.ImportPreviewMaskingTest do
  @moduledoc """
  The import preview over the API: a key whose user may not see the tenant's
  data unmasked gets the existing values of a test masked in the diff.
  """

  # async: false — the tenant's mask lists have to be in the global SettingsCache.
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test, as: TestResource

  @bearer "Bearer stored-abc123"

  setup %{conn: conn} do
    tenant = create_tenant(%{mask_headers: ["authorization"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    stored =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Payment mock",
          type: :mock,
          status_code: 200,
          response_headers: %{"Authorization" => @bearer}
        },
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.create!(tenant: tenant.id)

    document =
      stored
      |> Exporter.export_test()
      |> put_in(["response", "headers"], %{"Authorization" => "Bearer from-file"})
      |> Exporter.to_yaml()

    %{
      conn: put_req_header(conn, "content-type", "application/json"),
      tenant: tenant,
      document: document
    }
  end

  defp preview(conn, tenant, role, document) do
    user = MaskingFixtures.member(tenant, to_string(role))
    key = create_api_key(user, tenant, %{role: role})

    conn
    |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
    |> post("/api/tenants/#{tenant.id}/import/validate", %{
      "data" => document,
      "import_mode" => "update_existing"
    })
  end

  test "a log viewer's key gets the existing value masked", ctx do
    conn = preview(ctx.conn, ctx.tenant, :log_viewer, ctx.document)

    assert %{"data" => %{"changes" => [%{"action" => "update"}]}} = json_response(conn, 200)
    refute conn.resp_body =~ "stored-abc123"
  end

  test "a tenant admin's key gets it as stored", ctx do
    conn = preview(ctx.conn, ctx.tenant, :tenant_admin, ctx.document)

    assert json_response(conn, 200)
    assert conn.resp_body =~ "stored-abc123"
  end
end
