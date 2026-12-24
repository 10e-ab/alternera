defmodule AlterneraWeb.ExportControllerTest do
  @moduledoc """
  What each API export archive carries.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.Archive
  alias Alternera.ExportImport.Importer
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
               "usage_plans" => 0,
               "trusted_issuers" => 0,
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

  describe "the Export page's selection (POST /export/selection)" do
    alias Alternera.Conversations.Threads
    alias Alternera.Intakes.Submissions
    alias Alternera.Intakes.Types
    alias Alternera.Landscape.People
    alias Alternera.Landscape.Systems
    alias Alternera.MaskingFixtures
    alias Alternera.Work.Tasks

    setup %{tenant: tenant} do
      admin = MaskingFixtures.member(tenant, "tenant_admin")
      fields = [%{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}]

      {:ok, used} = Types.create(tenant.id, admin, %{key: "request", name: "Request"}, fields)
      {:ok, _unused} = Types.create(tenant.id, admin, %{key: "change", name: "Change"}, fields)

      {:ok, orders} = Submissions.start(tenant.id, admin, used.id, "Orders to ERP", %{})
      {:ok, stock} = Submissions.start(tenant.id, admin, used.id, "Stock levels", %{})
      {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
      {:ok, crm} = Systems.create(tenant.id, admin, %{key: "crm", name: "CRM"})
      {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole"})
      {:ok, _kim} = People.create(tenant.id, admin, %{name: "Kim Lee"})

      task = fn title, on ->
        {:ok, task} = Tasks.add(tenant.id, admin, Map.put(on, :title, title))
        task
      end

      task.("Map the fields", %{intake_id: orders.id})
      task.("Count the stock", %{intake_id: stock.id})
      task.("Renew the certificate", %{system_id: erp.id})
      task.("Move the CRM", %{system_id: crm.id})

      say = fn subject, body ->
        {:ok, _} = Threads.add_message(tenant.id, admin, subject, %{kind: :note, body: body})
      end

      say.({:intake, orders.id}, "On the orders")
      say.({:intake, stock.id}, "On the stock")
      say.({:system, erp.id}, "On the ERP")
      say.({:system, crm.id}, "On the CRM")
      say.({:person, sam.id}, "On Sam")

      create_client(tenant, %{display_name: "erp-client"})

      %{admin: admin, orders: orders, stock: stock, erp: erp, crm: crm, sam: sam}
    end

    defp select(user, tenant, params) do
      conn =
        build_conn()
        |> log_in_user(user)
        |> post("/export/selection", Map.put(params, "tenant_id", tenant.id))

      {:ok, contents} = Archive.extract_archive(response(conn, 200))
      contents
    end

    defp titles(docs), do: docs |> Enum.map(& &1["title"]) |> Enum.sort()
    defp bodies(docs), do: docs |> Enum.map(& &1["body"]) |> Enum.sort()

    test "a ticked request travels with its tasks, conversation and type only", ctx do
      contents = select(ctx.admin, ctx.tenant, %{"requests" => [ctx.orders.id]})

      assert titles(contents.requests) == ["Orders to ERP"]
      assert titles(contents.work_tasks) == ["Map the fields"]
      assert bodies(contents.conversation_messages) == ["On the orders"]
      assert Enum.map(contents.request_types, & &1["key"]) == ["request"]
      assert contents.alert_rules == []
      assert (contents.tenant_resources[:systems] || []) == []
    end

    test "Export all carries the requests, tasks and conversations without being asked", ctx do
      conn =
        build_conn()
        |> log_in_user(ctx.admin)
        |> get("/export/all", %{"tenant_id" => ctx.tenant.id})

      {:ok, contents} = Archive.extract_archive(response(conn, 200))

      assert titles(contents.requests) == ["Orders to ERP", "Stock levels"]

      assert titles(contents.work_tasks) ==
               ["Count the stock", "Map the fields", "Move the CRM", "Renew the certificate"]

      assert bodies(contents.conversation_messages) ==
               ["On Sam", "On the CRM", "On the ERP", "On the orders", "On the stock"]
    end

    test "the specs travel with Export all, and one by one when ticked", ctx do
      alias Alternera.Specs.Library

      {:ok, quotations} = Library.create(ctx.tenant.id, ctx.admin, %{name: "Sales quotations"})
      {:ok, _orders} = Library.create(ctx.tenant.id, ctx.admin, %{name: "Orders"})
      {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, quotations.id, :system, ctx.erp.id)

      conn =
        build_conn()
        |> log_in_user(ctx.admin)
        |> get("/export/all", %{"tenant_id" => ctx.tenant.id})

      {:ok, contents} = Archive.extract_archive(response(conn, 200))

      assert Enum.map(contents.specs, & &1["name"]) |> Enum.sort() == [
               "Orders",
               "Sales quotations"
             ]

      contents = select(ctx.admin, ctx.tenant, %{"specs" => [quotations.id]})

      assert [%{"name" => "Sales quotations", "links" => [%{"kind" => "system", "key" => "erp"}]}] =
               contents.specs

      # An id of another tenant, or no id at all, names no spec.
      other = create_tenant()
      stranger = MaskingFixtures.member(other, "tenant_admin")
      {:ok, theirs} = Library.create(other.id, stranger, %{name: "Theirs"})

      contents = select(ctx.admin, ctx.tenant, %{"specs" => [theirs.id, "nonsense"]})
      assert contents.specs == []
    end

    test "a ticked request imports into a tenant without its type", ctx do
      zip =
        build_conn()
        |> log_in_user(ctx.admin)
        |> post("/export/selection", %{
          "tenant_id" => ctx.tenant.id,
          "requests" => [ctx.orders.id]
        })
        |> response(200)

      target = create_tenant()
      {:ok, preview} = Importer.validate(zip, target.id, mode: :create_only)
      assert preview.valid, inspect(preview.errors)

      {:ok, results} = Importer.apply_import(zip, target.id, :create_only)
      assert results.requests.created == 1, inspect(results.requests)
      assert results.request_types.created == 1
      assert results.work_tasks.created == 1, inspect(results.work_tasks)
      assert results.conversation_messages.created == 1
    end

    test "nothing of the requests ticked writes none of them", ctx do
      contents = select(ctx.admin, ctx.tenant, %{"groups" => ["environments"]})

      assert contents.requests == []
      assert contents.work_tasks == []
      assert contents.conversation_messages == []
      assert contents.request_types == []
      assert [_saved] = contents.tenant_resources.environments
    end

    test "a ticked system travels alone, with the task and conversation on it", ctx do
      contents = select(ctx.admin, ctx.tenant, %{"systems" => [ctx.erp.id]})

      assert Enum.map(contents.tenant_resources.systems, & &1["key"]) == ["erp"]
      assert titles(contents.work_tasks) == ["Renew the certificate"]
      assert bodies(contents.conversation_messages) == ["On the ERP"]
      assert contents.requests == []
      assert (contents.tenant_resources[:people] || []) == []
    end

    test "a ticked person travels alone, with their conversation", ctx do
      contents = select(ctx.admin, ctx.tenant, %{"people" => [ctx.sam.id]})

      assert Enum.map(contents.tenant_resources.people, & &1["name"]) == ["Sam Cole"]
      assert bodies(contents.conversation_messages) == ["On Sam"]
      assert contents.work_tasks == []
    end

    test "the groups are written whole, an unknown one ignored", ctx do
      contents =
        select(ctx.admin, ctx.tenant, %{
          "groups" => ["request_types", "alert_rules", "clients", "no_such_group"]
        })

      assert contents.request_types |> Enum.map(& &1["key"]) |> Enum.sort() ==
               ["change", "request"]

      assert Enum.map(contents.tenant_resources.clients, & &1["display_name"]) == ["erp-client"]
      assert contents.requests == []
      refute Map.has_key?(contents.tenant_resources, :environments)
    end

    test "the tasks on neither a request nor a system travel with Other tasks", ctx do
      {:ok, _} = Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Order new laptops"})

      assert select(ctx.admin, ctx.tenant, %{"requests" => [ctx.orders.id]}).work_tasks
             |> titles() == ["Map the fields"]

      assert select(ctx.admin, ctx.tenant, %{"groups" => ["other_tasks"]}).work_tasks
             |> titles() == ["Order new laptops"]
    end

    test "the usage plans and trusted issuers are groups of their own", ctx do
      plan =
        Alternera.Accounts.UsagePlan
        |> Ash.Changeset.for_create(
          :create,
          %{tenant_id: ctx.tenant.id, name: "gold", rate_requests: 100, rate_per_seconds: 60},
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      Alternera.JwtTestHelpers.create_issuer!(ctx.tenant, %{
        name: "idp",
        unmapped_usage_plan_id: plan.id
      })

      contents = select(ctx.admin, ctx.tenant, %{"groups" => ["usage_plans"]})
      assert [%{"name" => "gold", "rate_requests" => 100}] = contents.tenant_resources.usage_plans
      assert (contents.tenant_resources[:trusted_issuers] || []) == []

      contents = select(ctx.admin, ctx.tenant, %{"groups" => ["trusted_issuers"]})

      assert [%{"name" => "idp", "unmapped_usage_plan" => "gold"}] =
               contents.tenant_resources.trusted_issuers

      assert (contents.tenant_resources[:usage_plans] || []) == []

      # Only a tenant admin reads trusted issuers and JWT subjects.
      tester = MaskingFixtures.member(ctx.tenant, "test_admin")

      contents =
        select(tester, ctx.tenant, %{"groups" => ["usage_plans", "trusted_issuers", "clients"]})

      assert [%{"name" => "gold"}] = contents.tenant_resources.usage_plans
      assert (contents.tenant_resources[:trusted_issuers] || []) == []
      assert [client] = contents.tenant_resources.clients
      refute Map.has_key?(client, "jwt_subjects")
    end

    test "the clients are left out for an actor who may not read them", ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
      contents = select(viewer, ctx.tenant, %{"groups" => ["clients", "environments"]})

      assert (contents.tenant_resources[:clients] || []) == []
      assert [_saved] = contents.tenant_resources.environments
    end
  end
end
