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
      run(:save_intake_type, %{name: "Request", key: "request", fields: @fields}, tenant, admin)

    {:ok, tenant: tenant, admin: admin}
  end

  defp run(action, args, tenant, actor) do
    IntakeTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  # What approval waits for: the builder's review done.
  defp reviewed!(id, ctx) do
    {:ok, _} =
      Alternera.Mcp.WorkTools
      |> Ash.ActionInput.for_action(
        :plan_request,
        %{
          request: id,
          checked: ~w(request systems technical files),
          flows: [%{"name" => "Orders"}],
          estimate: %{"agent" => 60}
        },
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )
      |> Ash.run_action()
  end

  test "a log viewer starts, fills in and submits their own intake; a system by key", ctx do
    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)
    {:ok, _} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [])

    assert {:ok, %{id: id, status: :draft, missing_required: missing}} =
             run(
               :start_intake,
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
               :update_intake,
               %{intake: id, answers: %{"purpose" => "Sync"}},
               ctx.tenant,
               viewer
             )

    assert %{"purpose" => "Sync", "providing_system" => %{"name" => "ERP"}} = answers

    assert {:error, message} = run(:submit_intake, %{intake: id}, ctx.tenant, viewer)
    assert inspect(message) =~ "trigger is required"

    {:ok, _} =
      run(:update_intake, %{intake: id, answers: %{"trigger" => "Event"}}, ctx.tenant, viewer)

    assert {:ok, %{status: :submitted}} = run(:submit_intake, %{intake: id}, ctx.tenant, viewer)

    assert {:ok, %{count: 1, intakes: [%{id: ^id}]}} =
             run(:list_intakes, %{requester: "me", status: "submitted"}, ctx.tenant, viewer)
  end

  test "an unknown reference is refused by name", ctx do
    assert {:error, message} =
             run(
               :start_intake,
               %{type: "request", title: "X", answers: %{"providing_system" => "nowhere"}},
               ctx.tenant,
               ctx.admin
             )

    assert inspect(message) =~ "Providing system"
  end

  test "a log viewer cannot edit another's intake nor do a tenant admin's work", ctx do
    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)

    {:ok, %{id: id}} =
      run(:start_intake, %{type: "request", title: "Admin's"}, ctx.tenant, ctx.admin)

    assert {:ok, %{title: "Admin's"}} = run(:get_intake, %{intake: id}, ctx.tenant, viewer)

    assert {:error, message} =
             run(:update_intake, %{intake: id, title: "Mine now"}, ctx.tenant, viewer)

    assert inspect(message) =~ "permission"
    assert {:error, _} = run(:submit_intake, %{intake: id}, ctx.tenant, viewer)

    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})

    for {action, args} <- [
          save_intake_type: %{name: "Mine", fields: @fields},
          change_intake_status: %{intake: id, to: :declined},
          link_intake: %{intake: id, kind: :pipeline, target: pipeline.id},
          assign_intake: %{intake: id, assignee: "me"}
        ] do
      assert {:error, %Ash.Error.Forbidden{}} = run(action, args, ctx.tenant, viewer)
    end
  end

  test "a tenant admin moves, assigns and links; the Markdown names it all", ctx do
    {:ok, %{id: id}} =
      run(
        :start_intake,
        %{
          type: "request",
          title: "Orders",
          answers: %{"purpose" => "Sync", "trigger" => "Event"}
        },
        ctx.tenant,
        ctx.admin
      )

    {:ok, _} = run(:submit_intake, %{intake: id}, ctx.tenant, ctx.admin)
    reviewed!(id, ctx)

    assert {:ok, %{status: :approved}} =
             run(
               :change_intake_status,
               %{intake: id, to: :approved, note: "Go"},
               ctx.tenant,
               ctx.admin
             )

    assert {:ok, %{assignee_id: assignee}} =
             run(:assign_intake, %{intake: id, assignee: "me"}, ctx.tenant, ctx.admin)

    assert assignee == ctx.admin.id

    PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders flow"})

    assert {:ok, %{name: "Orders flow"}} =
             run(
               :link_intake,
               %{intake: id, kind: :pipeline, target: "Orders flow"},
               ctx.tenant,
               ctx.admin
             )

    assert {:ok, %{answers: [%{key: "purpose", label: "Purpose", value: "Sync"} | _], links: [_]}} =
             run(:get_intake, %{intake: id}, ctx.tenant, ctx.admin)

    assert {:ok, %{markdown: markdown}} =
             run(:get_intake, %{intake: id, format: "markdown"}, ctx.tenant, ctx.admin)

    assert markdown =~ "# Orders"
    assert markdown =~ "## Purpose"
    assert markdown =~ "## Unanswered"
    assert markdown =~ "Pipeline: Orders flow"
    assert markdown =~ "Approved"

    assert {:ok, %{unlinked: true}} =
             run(
               :unlink_intake,
               %{intake: id, kind: :pipeline, target: "Orders flow"},
               ctx.tenant,
               ctx.admin
             )
  end

  test "types: a field change is a new version, an older version is still read", ctx do
    fields = @fields ++ [%{"key" => "volume", "label" => "Volume", "type" => "number"}]

    assert {:ok, %{new_version: 2}} =
             run(:save_intake_type, %{type: "request", fields: fields}, ctx.tenant, ctx.admin)

    assert {:ok, %{versions: [1, 2], version: 1, fields: old}} =
             run(:get_intake_type, %{type: "request", version: 1}, ctx.tenant, ctx.admin)

    assert length(old) == 3

    assert {:ok, %{key: "request-copy"}} =
             run(:copy_intake_type, %{type: "request"}, ctx.tenant, ctx.admin)

    assert {:ok, %{archived: true}} =
             run(:archive_intake_type, %{type: "request"}, ctx.tenant, ctx.admin)

    {:ok, %{intake_types: active}} = run(:list_intake_types, %{}, ctx.tenant, ctx.admin)
    refute Enum.any?(active, &(&1.key == "request"))
  end
end
