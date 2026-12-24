defmodule AlterneraWeb.ImportTenantResourcesTest do
  @moduledoc """
  The import page with an Export all archive's environments, variables,
  reverse sites and clients: an Include tick for each group the file
  carries, their counts in the preview's tiles, and a Results card per
  group with what was written and what failed, so a write the tenant's
  licence or the user's role refuses is not only logged.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.ExportImport.Archive
  alias Alternera.Licensing
  alias Alternera.MaskingFixtures
  alias Alternera.Testing.Environment

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp archive(tenant) do
    docs = %{
      environments: [%{"name" => "qa"}],
      clients: [%{"display_name" => "billing", "groups" => ["finance"]}]
    }

    {:ok, zip} = Archive.create_archive([], [], tenant, tenant_resources: docs)
    zip
  end

  defp preview(conn, tenant, zip) do
    conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))
    {:ok, view, _html} = live(conn, "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "export.zip", content: zip, type: "application/zip"}
    ])
    |> render_upload("export.zip")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  defp environments(tenant) do
    Environment
    |> Ash.Query.filter(tenant_id == ^tenant.id and builtin == false)
    |> Ash.read!(tenant: tenant.id, authorize?: false)
    |> Enum.map(& &1.name)
  end

  test "each group the file carries has a tick and counts in the tiles", %{
    conn: conn,
    tenant: tenant
  } do
    view = preview(conn, tenant, archive(tenant))

    assert has_element?(view, "#import-include-environments[checked]")
    assert has_element?(view, "#import-include-clients[checked]")
    refute has_element?(view, "#import-include-variables")
    refute has_element?(view, "#import-include-reverse_sites")
    # New: the environment and the client.
    assert has_element?(view, "#import-preview-tiles p", ~r/^\s*2\s*$/)

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-environments", "Created: 1")
    refute has_element?(view, "#import-results-environments[data-failed]")
    assert has_element?(view, "#import-results-clients", "Created: 1")
    refute has_element?(view, "#import-results-variables")
    assert environments(tenant) == ["qa"]
  end

  test "usage plans and trusted issuers have a tick and a Results card each", %{
    conn: conn,
    tenant: tenant
  } do
    docs = %{
      usage_plans: [%{"name" => "gold", "rate_requests" => 100, "rate_per_seconds" => 60}],
      trusted_issuers: [
        %{
          "name" => "idp",
          "issuer" => "https://idp.example.com/",
          "jwks_url" => "https://idp.example.com/jwks.json",
          "audiences" => ["orders-api"],
          "unmapped_usage_plan" => "gold"
        }
      ]
    }

    {:ok, zip} = Archive.create_archive([], [], tenant, tenant_resources: docs)
    view = preview(conn, tenant, zip)

    assert has_element?(view, "#import-include-usage_plans[checked]")
    assert has_element?(view, "#import-include-trusted_issuers[checked]")
    refute has_element?(view, "#import-include-reverse_sites")

    view |> element("#import-include-trusted_issuers") |> render_click()
    refute has_element?(view, "#import-include-trusted_issuers[checked]")
    view |> element("#import-include-trusted_issuers") |> render_click()
    assert has_element?(view, "#import-include-trusted_issuers[checked]")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-usage_plans", "Created: 1")
    assert has_element?(view, "#import-results-trusted_issuers", "Created: 1")
    refute has_element?(view, "#import-results-trusted_issuers[data-failed]")

    assert [%{name: "idp", unmapped_usage_plan_id: plan_id}] =
             Alternera.Accounts.TrustedIssuer
             |> Ash.Query.filter(tenant_id == ^tenant.id)
             |> Ash.read!(tenant: tenant.id, authorize?: false)

    assert is_binary(plan_id)
  end

  test "a write the licence refuses shows as failed with its reason", %{
    conn: conn,
    tenant: tenant
  } do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: false})
    )

    view = preview(conn, tenant, archive(tenant))
    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-environments[data-failed]", "Failed: 1")
    refute has_element?(view, "#import-results-clients[data-failed]")
    assert has_element?(view, "#import-results-environments-errors li", "qa")
    assert environments(tenant) == []
  end

  test "unticking a group leaves it out of the preview and the import", %{
    conn: conn,
    tenant: tenant
  } do
    view = preview(conn, tenant, archive(tenant))

    view |> element("#import-include-environments") |> render_click()

    refute has_element?(view, "#import-include-environments[checked]")
    assert has_element?(view, "#import-include-environments")

    view |> element("button[phx-click='apply_import']") |> render_click()

    refute has_element?(view, "#import-results-environments")
    assert has_element?(view, "#import-results-clients", "Created: 1")
    assert environments(tenant) == []
  end
end
