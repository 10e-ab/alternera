defmodule Alternera.Mcp.IntakeToolsTest do
  @moduledoc """
  Intake's MCP tools (spec 071, FR-020): the same operations and the same
  access rules as the Intake screen, run as the key's user.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.IntakeTools
  alias Alternera.PipelineFactory
  alias Alternera.TestHelpers

  @fields [
    %{"key" => "purpose", "label" => "Purpose", "type" => "long_text", "required" => true},
    %{
      "key" => "trigger",
      "label" => "Trigger",
      "type" => "single_choice",
      "required" => true,
      "options" => ["Event", "Schedule"]
    },
    %{"key" => "providing_system", "label" => "Providing system", "type" => "system"}
  ]

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.member_with_key(tenant, :tenant_admin)

    {:ok, %{key: "request"}} =
      run(:save_request_type, %{name: "Request", key: "request", fields: @fields}, tenant, admin)

    {:ok, tenant: tenant, admin: admin}
  end

  defp run(action, args, tenant, actor) do
    IntakeTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  test "a log viewer starts, fills in and submits their own intake; a system by key", ctx do
    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)
    {:ok, _} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [])

    assert {:ok, %{id: id, status: :draft, missing_required: missing}} =
             run(
               :create_request,
               %{
                 type: "request",
                 title: "Orders to ERP",
                 answers: %{"providing_system" => "erp"}
               },
               ctx.tenant,
               viewer
             )

    assert Enum.map(missing, & &1.key) == ["purpose", "trigger"]

    assert {:ok, %{answers: answers, missing_required: [%{key: "trigger", label: "Trigger"}]}} =
             run(
               :update_request,
               %{request: id, answers: %{"purpose" => "Sync"}},
               ctx.tenant,
               viewer
             )

    assert %{"purpose" => "Sync", "providing_system" => %{"name" => "ERP"}} = answers

    assert {:error, message} = run(:submit_request, %{request: id}, ctx.tenant, viewer)
    assert inspect(message) =~ "trigger is required"

    {:ok, _} =
      run(:update_request, %{request: id, answers: %{"trigger" => "Event"}}, ctx.tenant, viewer)

    assert {:ok, %{status: :submitted}} = run(:submit_request, %{request: id}, ctx.tenant, viewer)

    assert {:ok, %{count: 1, requests: [%{id: ^id}]}} =
             run(:list_requests, %{requester: "me", status: "submitted"}, ctx.tenant, viewer)
  end

  test "update_request takes a flow's ends, the system in between and its pipeline", ctx do
    {:ok, shop} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "shop", name: "Shop"}, [])
    {:ok, queue} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "queue", name: "Queue"}, [])
    {:ok, erp} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [])
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})

    {:ok, %{id: id}} =
      run(:create_request, %{type: "request", title: "Orders"}, ctx.tenant, ctx.admin)

    assert {:ok, _} =
             run(
               :update_request,
               %{
                 request: id,
                 systems: [
                   %{"id" => shop.id, "role" => "sends"},
                   %{"id" => queue.id, "role" => "between"},
                   %{"id" => erp.id, "role" => "receives"}
                 ],
                 flows: [
                   %{
                     "name" => "Order batch",
                     "from" => shop.id,
                     "comes_through" => queue.id,
                     "goes_through" => " ",
                     "to" => [erp.id, " ", erp.id],
                     "pipeline_id" => to_string(pipeline.id)
                   },
                   %{"name" => "Plain", "from" => [""], "to" => [], "comes_through" => ""},
                   %{
                     "name" => "Report",
                     "from" => [],
                     "goes_through" => queue.id,
                     "to" => [shop.id]
                   }
                 ]
               },
               ctx.tenant,
               ctx.admin
             )

    # One id is a list of one, blanks and repeats go; an end of only blanks
    # is left out (every sender), an empty one kept (Alternera itself).
    {:ok, %{flows: flows}} = run(:get_request, %{request: id}, ctx.tenant, ctx.admin)

    # Each flow has an id of its own.
    assert flows |> Enum.map(& &1["id"]) |> Enum.uniq() |> length() == 3

    assert Enum.map(flows, &Map.delete(&1, "id")) == [
             %{
               "name" => "Order batch",
               "from" => [shop.id],
               "comes_through" => queue.id,
               "to" => [erp.id],
               "pipeline_id" => to_string(pipeline.id)
             },
             %{"name" => "Plain", "to" => []},
             %{"name" => "Report", "from" => [], "goes_through" => queue.id, "to" => [shop.id]}
           ]

    assert {:error, error} =
             run(
               :update_request,
               %{request: id, systems: [%{"id" => shop.id, "role" => "middle"}]},
               ctx.tenant,
               ctx.admin
             )

    assert inspect(error) =~ "between"

    # A pipeline new to the flows must be the tenant's: one of another
    # tenant, or none at all, would mark the flow built.
    elsewhere = PipelineFactory.insert_pipeline(%{tenant_id: TestHelpers.create_tenant().id})

    for stranger <- [to_string(elsewhere.id), Ecto.UUID.generate(), "not-an-id"] do
      assert {:error, error} =
               run(
                 :update_request,
                 %{request: id, flows: flows ++ [%{"name" => "Odd", "pipeline_id" => stranger}]},
                 ctx.tenant,
                 ctx.admin
               )

      assert inspect(error) =~ "not a pipeline of this tenant"
    end

    # One the request already held is kept as it is, without a new check.
    assert {:ok, _} =
             run(
               :update_request,
               %{request: id, flows: flows ++ [%{"name" => "More"}]},
               ctx.tenant,
               ctx.admin
             )
  end

  test "an unknown reference is refused by name", ctx do
    assert {:error, message} =
             run(
               :create_request,
               %{type: "request", title: "X", answers: %{"providing_system" => "nowhere"}},
               ctx.tenant,
               ctx.admin
             )

    assert inspect(message) =~ "Providing system"
  end

  test "a log viewer cannot edit another's intake nor do a tenant admin's work", ctx do
    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)

    {:ok, %{id: id}} =
      run(:create_request, %{type: "request", title: "Admin's"}, ctx.tenant, ctx.admin)

    assert {:ok, %{title: "Admin's"}} = run(:get_request, %{request: id}, ctx.tenant, viewer)

    assert {:error, message} =
             run(:update_request, %{request: id, title: "Mine now"}, ctx.tenant, viewer)

    assert inspect(message) =~ "permission"
    assert {:error, _} = run(:submit_request, %{request: id}, ctx.tenant, viewer)

    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})

    for {action, args} <- [
          save_request_type: %{name: "Mine", fields: @fields},
          change_request_status: %{request: id, to: :declined},
          link_request: %{request: id, kind: :pipeline, target: pipeline.id},
          assign_request: %{request: id, assignee: "me"}
        ] do
      assert {:error, %Ash.Error.Forbidden{}} = run(action, args, ctx.tenant, viewer)
    end
  end

  test "a developer edits another's intake, moves, assigns, links and writes a form", ctx do
    developer = TestHelpers.member_with_key(ctx.tenant, :developer)

    {:ok, %{id: id}} =
      run(
        :create_request,
        %{
          type: "request",
          title: "Admin's",
          answers: %{"purpose" => "Sync", "trigger" => "Event"}
        },
        ctx.tenant,
        ctx.admin
      )

    assert {:ok, %{title: "Ours"}} =
             run(:update_request, %{request: id, title: "Ours"}, ctx.tenant, developer)

    {:ok, _} = run(:submit_request, %{request: id}, ctx.tenant, ctx.admin)

    assert {:ok, %{status: :approved}} =
             run(:change_request_status, %{request: id, to: :approved}, ctx.tenant, developer)

    assert {:ok, %{assignee_id: assignee}} =
             run(:assign_request, %{request: id, assignee: "me"}, ctx.tenant, developer)

    assert assignee == developer.id

    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})

    assert {:ok, _} =
             run(
               :link_request,
               %{request: id, kind: :pipeline, target: pipeline.id},
               ctx.tenant,
               developer
             )

    assert {:ok, _} =
             run(:save_request_type, %{name: "Mine", fields: @fields}, ctx.tenant, developer)
  end

  test "a tenant admin moves, assigns and links; the Markdown names it all", ctx do
    {:ok, %{id: id}} =
      run(
        :create_request,
        %{
          type: "request",
          title: "Orders",
          answers: %{"purpose" => "Sync", "trigger" => "Event"}
        },
        ctx.tenant,
        ctx.admin
      )

    {:ok, _} = run(:submit_request, %{request: id}, ctx.tenant, ctx.admin)

    assert {:ok, %{status: :approved}} =
             run(
               :change_request_status,
               %{request: id, to: :approved, note: "Go"},
               ctx.tenant,
               ctx.admin
             )

    assert {:ok, %{assignee_id: assignee}} =
             run(:assign_request, %{request: id, assignee: "me"}, ctx.tenant, ctx.admin)

    assert assignee == ctx.admin.id

    PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders flow"})

    assert {:ok, %{name: "Orders flow"}} =
             run(
               :link_request,
               %{request: id, kind: :pipeline, target: "Orders flow"},
               ctx.tenant,
               ctx.admin
             )

    assert {:ok, %{answers: answers, links: [_]}} =
             run(:get_request, %{request: id}, ctx.tenant, ctx.admin)

    # Each answer names the tab it is on: a field with no section of the
    # three is placed by its kind.
    assert [
             %{key: "purpose", label: "Purpose", value: "Sync", section: "The request"},
             %{key: "trigger", section: "Technical details"} | _
           ] = answers

    assert {:ok, %{markdown: markdown}} =
             run(:get_request, %{request: id, format: "markdown"}, ctx.tenant, ctx.admin)

    assert markdown =~ "# Orders"
    assert markdown =~ "## The request\n\n### Purpose\n\nSync\n"
    assert markdown =~ "## Technical details\n\n- trigger: Event\n"
    assert markdown =~ "## Unanswered"
    assert markdown =~ "- providing_system: Providing system, on Technical details"
    assert markdown =~ "Pipeline: Orders flow"
    assert markdown =~ "Approved"

    assert {:ok, %{unlinked: true}} =
             run(
               :unlink_request,
               %{request: id, kind: :pipeline, target: "Orders flow"},
               ctx.tenant,
               ctx.admin
             )
  end

  test "types: a field change is a new version, an older version is still read", ctx do
    fields = @fields ++ [%{"key" => "volume", "label" => "Volume", "type" => "number"}]

    assert {:ok, %{new_version: 2}} =
             run(:save_request_type, %{type: "request", fields: fields}, ctx.tenant, ctx.admin)

    assert {:ok, %{versions: [1, 2], version: 1, fields: old}} =
             run(:get_request_type, %{type: "request", version: 1}, ctx.tenant, ctx.admin)

    assert length(old) == 3

    assert {:ok, %{key: "request-copy"}} =
             run(:copy_request_type, %{type: "request"}, ctx.tenant, ctx.admin)

    assert {:ok, %{archived: true}} =
             run(:archive_request_type, %{type: "request"}, ctx.tenant, ctx.admin)

    {:ok, %{request_types: active}} = run(:list_request_types, %{}, ctx.tenant, ctx.admin)
    refute Enum.any?(active, &(&1.key == "request"))
  end

  test "a request names the spec it changes, by name; reads and the spec's history say so", ctx do
    alias Alternera.Intakes.Submissions
    alias Alternera.Mcp.SpecTools
    alias Alternera.Specs.Library

    {:ok, erp} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [])
    {:ok, spec} = Library.create(ctx.tenant.id, ctx.admin, %{name: "Sales quotations"})
    {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, spec.id, :system, erp.id, role: "receives")
    {:ok, flow} = Library.put_flow(ctx.tenant.id, ctx.admin, spec.id, %{name: "Create"})

    assert {:error, error} =
             run(
               :create_request,
               %{type: "request", title: "X", spec: "No such spec"},
               ctx.tenant,
               ctx.admin
             )

    assert Exception.message(error) =~ "No such spec"

    assert {:ok, %{id: id, spec: %{id: spec_id, name: "Sales quotations"}}} =
             run(
               :create_request,
               %{
                 type: "request",
                 title: "Quotations, reworked",
                 spec: "sales quotations",
                 answers: %{"purpose" => "Rework", "trigger" => "Event"}
               },
               ctx.tenant,
               ctx.admin
             )

    assert spec_id == spec.id

    {:ok, read} = run(:get_request, %{request: id}, ctx.tenant, ctx.admin)
    assert read.spec == %{id: spec.id, name: "Sales quotations"}
    assert read.flows == [flow]
    assert read.systems == [%{"id" => erp.id, "role" => "receives"}]

    {:ok, %{markdown: brief}} =
      run(:get_request, %{request: id, format: "brief"}, ctx.tenant, ctx.admin)

    assert brief =~ "- **Changes the spec:** Sales quotations (the systems, flows and data below"

    # A flow sent back without its id is the same flow; one more is added.
    assert {:ok, _} =
             run(
               :update_request,
               %{request: id, flows: [%{"name" => "Create"}, %{"name" => "Approve"}]},
               ctx.tenant,
               ctx.admin
             )

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, id)
    assert hd(request.flows)["id"] == flow["id"]
    {:ok, request} = Submissions.submit(request, ctx.admin, %{})
    {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
    {:ok, _built} = Submissions.transition(request, ctx.admin, :built)

    {:ok, %{entries: entries}} =
      SpecTools
      |> Ash.ActionInput.for_action(:get_spec_history, %{spec: spec.id},
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )
      |> Ash.run_action()

    assert %{reason: reason, changes: [%{what: "Added the flow", after: "Approve"}]} =
             Enum.find(entries, &Map.has_key?(&1, :reason))

    assert reason == %{
             request_id: id,
             request: "Quotations, reworked",
             says: "from the request Quotations, reworked"
           }

    # An entry made by hand names no reason.
    assert Enum.any?(entries, &(not Map.has_key?(&1, :reason)))
  end
end
