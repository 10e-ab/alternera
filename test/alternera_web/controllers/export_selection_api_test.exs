defmodule AlterneraWeb.ExportSelectionApiTest do
  @moduledoc """
  A script moves chosen records between tenants with an API key: one record
  by its name (`GET …/<kind>/:id/export`) and several at once
  (`POST …/export/selection`), each imported into another tenant. What the
  selection cannot follow is refused, never left out in silence.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.SpecsFixtures, only: [member: 2, pipeline!: 2]
  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
  alias Alternera.ExportImport.Archive
  alias Alternera.ExportImport.Importer
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Recipe
  alias Alternera.Pipelines.Schema
  alias Alternera.Specs.Library
  alias Alternera.Testing.Test, as: TestResource
  alias Alternera.Work.Tasks

  setup do
    source = create_tenant()
    target = create_tenant()
    admin = member(source, "tenant_admin")

    callee = pipeline!(source, "tax")

    caller =
      PipelineFactory.insert_pipeline(%{
        tenant_id: source.id,
        name: "checkout",
        implementation: [%{"plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}]
      })

    Ash.create!(
      TestResource,
      %{tenant_id: source.id, name: "Orders mock", type: :mock, status_code: 200},
      tenant: source.id,
      authorize?: false
    )

    Recipe
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: source.id,
        title: "Retry an order",
        description: "Retries.",
        pipeline_text: "name: retry\n",
        tests_text: "- name: a test\n"
      },
      tenant: source.id,
      authorize?: false,
      private_arguments: %{checked: true}
    )
    |> Ash.create!()

    {:ok, _schema} =
      Schema.create(
        %{tenant_id: source.id, name: "shop/Order", body: %{"type" => "object"}},
        actor: admin,
        tenant: source.id
      )

    {:ok, _api} =
      ApiDefinition.create(
        %{
          tenant_id: source.id,
          name: "Quotations API",
          namespace: "quotations",
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Quotations", "version" => "1"},
            "paths" => %{}
          }
        },
        actor: admin,
        tenant: source.id
      )

    {:ok, spec} = Library.create(source.id, admin, %{name: "Sales quotations", features: ["All"]})

    {:ok, _} =
      Library.add_scenario(source.id, admin, spec.id, %{
        feature: "All",
        text: "An accepted quotation becomes an order"
      })

    {:ok, type} =
      Types.create(source.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, request} = Submissions.start(source.id, admin, type.id, "Orders to ERP", %{})
    {:ok, _} = Tasks.add(source.id, admin, %{title: "Map the fields", intake_id: request.id})

    {:ok, _} =
      Threads.add_message(source.id, admin, {:intake, request.id}, %{body: "On the orders"})

    {:ok, _} = Systems.create(source.id, admin, %{key: "erp", name: "The ERP"})
    {:ok, _} = People.create(source.id, admin, %{name: "Sam Cole"})

    %{
      source: source,
      target: target,
      admin: admin,
      request: request,
      type: type,
      caller: caller,
      api: api(source, :tenant_admin)
    }
  end

  defp api(tenant, role) do
    user = member(tenant, to_string(role))
    key = create_api_key(user, tenant, %{role: role}).__metadata__[:plaintext_api_key]

    build_conn()
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
  end

  defp export(conn, tenant, path), do: get(conn, "/api/tenants/#{tenant.id}/#{path}/export")

  defp select(conn, tenant, body),
    do: post(conn, "/api/tenants/#{tenant.id}/export/selection", Jason.encode!(body))

  defp contents(conn) do
    {:ok, contents} = Archive.extract_archive(response(conn, 200))
    contents
  end

  defp names(docs), do: docs |> Enum.map(& &1["name"]) |> Enum.sort()

  for {path, name, group} <- [
        {"pipelines", "tax", :pipelines},
        {"tests", "Orders mock", :tests},
        {"recipes", "retry_an_order", :recipes},
        {"schemas", "shop/Order", :schemas},
        {"api-definitions", "Quotations API", :api_definitions},
        {"specs", "sales quotations", :specs},
        {"requests", "Orders to ERP", :requests},
        {"systems", "erp", :systems},
        {"people", "Sam Cole", :people}
      ] do
    test "one of the #{path} is exported by its name and imported", ctx do
      file =
        ctx.api
        |> export(
          ctx.source,
          "#{unquote(path)}/#{URI.encode(unquote(name), &URI.char_unreserved?/1)}"
        )
        |> response(200)

      importer = member(ctx.target, "tenant_admin")

      assert {:ok, results} =
               Importer.apply_import(file, ctx.target.id, :create_only, actor: importer)

      assert results[unquote(group)].created == 1, inspect(results[unquote(group)])

      others =
        Map.drop(results, [unquote(group), :request_types, :work_tasks, :conversation_messages])

      assert for({key, %{created: n}} when is_integer(n) and n > 0 <- others, do: key) == []
    end
  end

  test "a request goes with its task and its conversation", ctx do
    contents = ctx.api |> export(ctx.source, "requests/#{ctx.request.id}") |> contents()

    assert [%{"title" => "Map the fields"}] = contents.work_tasks
    assert [%{"body" => "On the orders"}] = contents.conversation_messages
  end

  test "a name no record has is a 404, one that two have a 422 with their ids", ctx do
    assert %{"error" => error} =
             ctx.api |> export(ctx.source, "specs/Nothing") |> json_response(404)

    assert error =~ "Nothing"

    {:ok, second} =
      Submissions.start(ctx.source.id, ctx.admin, ctx.type.id, "Orders to ERP", %{})

    assert %{"error" => error} =
             ctx.api |> export(ctx.source, "requests/Orders%20to%20ERP") |> json_response(422)

    assert error =~ ctx.request.id and error =~ second.id
  end

  test "another tenant's record is not found, and its tenant refused", ctx do
    mine = api(ctx.target, :tenant_admin)
    assert mine |> export(ctx.target, "requests/#{ctx.request.id}") |> json_response(404)
    assert mine |> export(ctx.source, "requests/#{ctx.request.id}") |> json_response(403)
    assert mine |> select(ctx.source, %{"pipelines" => ["tax"]}) |> json_response(403)
  end

  test "a selection names its records, and brings the pipelines they call", ctx do
    body = %{"pipelines" => ["checkout"], "specs" => ["Sales quotations"], "systems" => ["erp"]}
    contents = ctx.api |> select(ctx.source, body) |> contents()

    assert names(contents.pipelines) == ["checkout", "tax"]
    assert names(contents.specs) == ["Sales quotations"]
    assert names(contents.tenant_resources.systems) == ["The ERP"]
    assert contents.tests == []
    assert contents.settings == nil

    alone = Map.put(body, "linked_pipelines", false)

    assert ctx.api |> select(ctx.source, alone) |> contents() |> Map.get(:pipelines) |> names() ==
             ["checkout"]
  end

  test "settings: true takes every section", ctx do
    assert %{settings: %{}} =
             ctx.api |> select(ctx.source, %{"settings" => true}) |> contents()
  end

  for {what, body, status, word} <- [
        {"nothing", %{}, 400, "Nothing to export"},
        {"an unknown key", %{"pipeline" => ["tax"]}, 400, "pipeline"},
        {"an unknown group", %{"groups" => ["proxy_users"]}, 400, "proxy_users"},
        {"an unknown section", %{"settings" => ["nonsense"]}, 400, "nonsense"},
        {"an unknown record", %{"pipelines" => ["tax", "gone"]}, 404, "gone"},
        {"a flag that is text", %{"pipelines" => ["tax"], "variable_values" => "no"}, 400,
         "variable_values"},
        {"ids that are no texts", %{"pipelines" => [1]}, 400, "pipelines"}
      ] do
    test "a selection of #{what} is refused", ctx do
      assert %{"error" => error} =
               ctx.api
               |> select(ctx.source, unquote(Macro.escape(body)))
               |> json_response(unquote(status))

      assert error =~ unquote(word)
    end
  end

  test "a group the role may not read is refused", ctx do
    developer = api(ctx.source, :developer)

    assert developer
           |> select(ctx.source, %{"groups" => ["trusted_issuers"]})
           |> json_response(403)

    for group <- ~w(clients environments) do
      assert developer |> select(ctx.source, %{"groups" => [group]}) |> response(200)
    end
  end
end
