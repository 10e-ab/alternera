defmodule AlterneraWeb.ExportControllerTest do
  @moduledoc """
  What each API export archive carries.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.Archive
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Recipe
  alias Alternera.Pipelines.Schema
  alias Alternera.Testing.Test, as: TestResource

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{})
    create_membership(user, tenant, "tenant_admin")
    key = create_api_key(user, tenant)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("accept", "application/json")

    {:ok, _test} =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Exported Test", type: :mock, status_code: 200},
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.create(tenant: tenant.id)

    {:ok, _pipeline} =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Exported Pipeline", host_pattern: "example.com"},
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.create(tenant: tenant.id)

    # A recipe past its check: the export does not run it.
    {:ok, _recipe} =
      Recipe
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          title: "Exported recipe",
          description: "Travels with Export All only.",
          pipeline_text: "name: exported recipe\n",
          tests_text: "- name: a test\n"
        },
        tenant: tenant.id,
        authorize?: false,
        private_arguments: %{checked: true}
      )
      |> Ash.create()

    %{conn: conn, tenant: tenant}
  end

  defp extract(conn) do
    assert response_content_type(conn, :zip)
    {:ok, contents} = Archive.extract_archive(response(conn, 200))
    contents
  end

  test "the full export carries tests, pipelines, recipes, schemas and settings", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, _schema} =
      Schema.create(
        %{tenant_id: tenant.id, name: "orders/Order", body: %{"type" => "object"}},
        tenant: tenant.id,
        authorize?: false
      )

    contents = conn |> get("/api/tenants/#{tenant.id}/export") |> extract()

    assert length(contents.tests) == 1
    assert length(contents.pipelines) == 1
    assert contents.settings["resource_type"] == "tenant_settings"
    assert [%{"resource_type" => "recipe", "slug" => "exported_recipe"}] = contents.recipes
    assert [%{"resource_type" => "schema", "name" => "orders/Order"}] = contents.schemas

    assert contents.meta["resource_counts"] ==
             %{
               "tests" => 1,
               "pipelines" => 1,
               "recipes" => 1,
               "schemas" => 1,
               # The schema's namespace has a definition that holds it.
               "api_definitions" => 1,
               "settings" => 1,
               # Format 17: none of these in the fixture tenant.
               # The built-in Saved environment.
               "environments" => 1,
               "variables" => 0,
               "reverse_sites" => 0,
               "clients" => 0,
               "systems" => 0,
               "dismissed_hosts" => 0,
               "people" => 0,
               # Format 18: the finance package's records, none here.
               "resource_records" => 0
             }
  end

  test "the tests export carries no settings", %{conn: conn, tenant: tenant} do
    contents = conn |> get("/api/tenants/#{tenant.id}/tests/export") |> extract()

    assert length(contents.tests) == 1
    assert contents.pipelines == []
    assert contents.settings == nil
    assert contents.recipes == []

    assert contents.meta["resource_counts"] ==
             %{
               "tests" => 1,
               "pipelines" => 0,
               "recipes" => 0,
               "schemas" => 0,
               "api_definitions" => 0,
               "settings" => 0
             }
  end

  test "the pipelines export carries no settings", %{conn: conn, tenant: tenant} do
    contents = conn |> get("/api/tenants/#{tenant.id}/pipelines/export") |> extract()

    assert contents.tests == []
    assert length(contents.pipelines) == 1
    assert contents.settings == nil
    assert contents.recipes == []

    assert contents.meta["resource_counts"] ==
             %{
               "tests" => 0,
               "pipelines" => 1,
               "recipes" => 0,
               "schemas" => 0,
               "api_definitions" => 0,
               "settings" => 0
             }
  end
end
