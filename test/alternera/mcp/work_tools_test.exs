defmodule Alternera.Mcp.WorkToolsTest do
  @moduledoc """
  The work MCP tools (plan 072 phase 5): tasks added and listed by
  request, given to a person by name or to the assistant; the assistant
  starting and finishing its task from its conversation key; and the
  builder's plan of a request.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Mcp.WorkTools
  alias Alternera.PipelineFactory
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)
    {:ok, types} = Types.list(tenant.id, actor)
    type = Enum.find(types, &(&1.default_key == "new_integration"))
    {:ok, request} = Submissions.start(tenant.id, actor, type.id, "Orders", %{})
    {:ok, _} = People.create(tenant.id, Alternera.SystemActor.new(), %{name: "Sam Cole"})
    {:ok, tenant: tenant, actor: actor, request: request}
  end

  defp run(action, args, ctx, actor \\ nil) do
    WorkTools
    |> Ash.ActionInput.for_action(action, args, actor: actor || ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp as_assistant(actor) do
    key = Map.put(actor.__metadata__.api_key, :conversation_id, Ecto.UUID.generate())
    Map.put(actor, :__metadata__, Map.put(actor.__metadata__, :api_key, key))
  end

  test "tasks are added for a person or the assistant and listed by request", ctx do
    assert {:ok, %{who: "Sam Cole", request: %{title: "Orders"}}} =
             run(
               :add_task,
               %{title: "Get a key", request: ctx.request.id, assignee: "Sam Cole"},
               ctx
             )

    assert {:ok, %{who: "assistant"}} =
             run(
               :add_task,
               %{title: "Draft it", request: ctx.request.id, assignee: "assistant"},
               ctx
             )

    assert {:error, error} = run(:add_task, %{title: "x", assignee: "Nobody Known"}, ctx)
    assert Exception.message(error) =~ "Nobody called Nobody Known"

    assert {:ok, %{count: 2}} = run(:list_tasks, %{request: ctx.request.id}, ctx)
    assert {:ok, %{count: 1}} = run(:list_tasks, %{person: "Sam Cole"}, ctx)
  end

  test "a guest is given a task as their user; without the login, as the person", ctx do
    tenant_id = ctx.tenant.id
    {:ok, sam} = People.get(tenant_id, ctx.actor, "Sam Cole")
    guest = TestHelpers.create_user(%{})
    {:ok, _} = People.update(sam, Alternera.SystemActor.new(), %{user_id: guest.id})
    add = fn -> run(:add_task, %{title: "Get a key", assignee: "Sam Cole"}, ctx) end

    assert {:ok, %{id: id}} = add.()
    assert {:ok, %{assignee_person_id: person_id, assignee_user_id: nil}} = task(id, tenant_id)
    assert person_id == sam.id

    Alternera.Accounts.UserTenantMembership
    |> Ash.Changeset.for_create(:add_guest, %{user_id: guest.id, tenant_id: tenant_id})
    |> Ash.create!(actor: Alternera.SystemActor.new())

    assert {:ok, %{id: id}} = add.()
    assert {:ok, %{assignee_user_id: user_id}} = task(id, tenant_id)
    assert user_id == guest.id
  end

  defp task(id, tenant_id),
    do: Ash.get(Alternera.Work.Task, id, authorize?: false, tenant: tenant_id)

  test "the assistant starts and finishes its task; done records a person's minutes", ctx do
    {:ok, %{id: id}} =
      run(:add_task, %{title: "Draft it", request: ctx.request.id, assignee: "assistant"}, ctx)

    assistant = as_assistant(ctx.actor)

    assert {:error, _} = run(:start_task, %{task: id}, ctx)
    assert {:ok, %{state: :working}} = run(:start_task, %{task: id}, ctx, assistant)

    assert {:ok, %{state: :waiting, result: "Asked about the peak."}} =
             run(
               :finish_task,
               %{task: id, result: "Asked about the peak.", waiting: true},
               ctx,
               assistant
             )

    {:ok, %{id: mine}} = run(:add_task, %{title: "Review", request: ctx.request.id}, ctx)

    assert {:ok, %{state: :done, people_minutes: 30}} =
             run(:update_task, %{task: mine, state: :done, minutes: 30}, ctx)
  end

  test "plan_request takes each of Check request's five sections, and refuses another", ctx do
    sections = ~w(request systems features technical files)

    assert {:ok, %{section_checks: checks}} =
             run(:plan_request, %{request: ctx.request.id, checked: sections}, ctx)

    assert Enum.sort(Map.keys(checks)) == Enum.sort(sections)
    assert %{"state" => "checked"} = checks["features"]

    assert {:error, _} = run(:plan_request, %{request: ctx.request.id, checked: ["scope"]}, ctx)
  end

  test "plan_request's estimate replaces the text the page kept beside the minutes", ctx do
    {:ok, _} =
      Submissions.plan(ctx.request, ctx.actor, %{
        estimate: %{
          "agent" => 240,
          "agent_text" => "4 hours",
          "people" => 60,
          "people_text" => "1 hour"
        }
      })

    assert {:ok, %{estimate: estimate}} =
             run(:plan_request, %{request: ctx.request.id, estimate: %{"agent" => 480}}, ctx)

    # The field the tool set says its new amount; the other keeps its words.
    assert estimate == %{"agent" => 480, "people" => 60, "people_text" => "1 hour"}
    assert Estimate.words(estimate, "agent") == "8 h"
    assert Estimate.words(estimate, "people") == "1 hour"
  end

  test "plan_request checks sections and sets the estimate", ctx do
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "orders"})
    pipeline_id = to_string(pipeline.id)

    assert {:ok,
            %{
              section_checks: %{"request" => %{"state" => "checked"}},
              estimate: %{"agent" => 240},
              flows: [%{"name" => "Order to ERP"}]
            }} =
             run(
               :plan_request,
               %{
                 request: ctx.request.id,
                 checked: ["request"],
                 estimate: %{"agent" => 240},
                 flows: [
                   %{
                     "name" => "Order to ERP",
                     "starts_when" => "An order is paid",
                     "from" => "shop-id",
                     "to" => ["erp-id"],
                     "pipeline_id" => pipeline_id,
                     "colour" => "red"
                   }
                 ]
               },
               ctx
             )

    # The ends and the pipeline are kept, one id as a list; other keys go.
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.actor, ctx.request.id)

    assert [
             %{
               "name" => "Order to ERP",
               "starts_when" => "An order is paid",
               "from" => ["shop-id"],
               "to" => ["erp-id"],
               "pipeline_id" => ^pipeline_id
             } = flow
           ] = request.flows

    refute Map.has_key?(flow, "colour")

    # The hand-over draft goes into the Build dialog's message field, unsent.
    assert {:ok, %{handover: "It **runs**."}} =
             run(:plan_request, %{request: ctx.request.id, handover: "It **runs**."}, ctx)

    assert {:error, error} =
             run(:plan_request, %{request: ctx.request.id, checked: ["nonsense"]}, ctx)

    assert Exception.message(error) =~ "Unknown sections"
  end

  test "plan_request says which scenarios the request changes and what proves them", ctx do
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "orders-to-erp"})

    test =
      Ash.create!(
        PipelineTest,
        %{
          pipeline_id: pipeline.id,
          name: "accepts a paid order",
          input: %{"method" => "POST", "url" => "http://shop.example/orders"}
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )

    test_id = test.id
    scenario = %{"kind" => "added", "feature" => "Orders", "text" => "The order is in the ERP"}

    # A test of a pipeline the request does not link is refused.
    assert {:error, error} =
             run(
               :plan_request,
               %{request: ctx.request.id, scenarios: [Map.put(scenario, "tests", [test_id])]},
               ctx
             )

    assert Exception.message(error) =~ "not a test of a pipeline linked to this request"

    # A refused scenario leaves the plan as it was.
    assert {:error, _error} =
             run(
               :plan_request,
               %{
                 request: ctx.request.id,
                 handover: "It runs now.",
                 scenarios: [Map.put(scenario, "tests", [test_id])]
               },
               ctx
             )

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.actor, ctx.request.id)
    assert request.handover_draft == nil
    assert request.scenario_changes == []

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.actor, ctx.request.id)
    {:ok, _link} = Submissions.link(request, ctx.actor, :pipeline, pipeline.id)

    assert {:ok, %{scenario_changes: [row]}} =
             run(
               :plan_request,
               %{
                 request: ctx.request.id,
                 scenarios: [
                   Map.merge(scenario, %{
                     "then" => ["The ERP has it within a minute"],
                     "why" => "Sales asked for it",
                     "tests" => [test_id],
                     "note" => "40 orders in the test environment"
                   })
                 ]
               },
               ctx
             )

    assert %{"id" => id} = row

    assert Map.delete(row, "id") == %{
             "kind" => "added",
             "feature" => "Orders",
             "text" => "The order is in the ERP",
             "given" => [],
             "then" => ["The ERP has it within a minute"],
             "why" => "Sales asked for it",
             "test_ids" => [test_id],
             "note" => "40 orders in the test environment"
           }

    # The assistant reads them back with the request.
    assert {:ok, %{scenario_changes: [%{"id" => ^id}]}} =
             Alternera.Mcp.IntakeTools
             |> Ash.ActionInput.for_action(:get_request, %{request: ctx.request.id},
               actor: ctx.actor,
               tenant: ctx.tenant.id
             )
             |> Ash.run_action()

    # With its id a row is changed, only the keys given.
    assert {:ok, %{scenario_changes: [%{"id" => ^id, "note" => "Tried by hand"} = changed]}} =
             run(
               :plan_request,
               %{request: ctx.request.id, scenarios: [%{"id" => id, "note" => "Tried by hand"}]},
               ctx,
               as_assistant(ctx.actor)
             )

    assert changed["test_ids"] == [test_id]
    assert changed["why"] == "Sales asked for it"

    assert {:error, error} =
             run(
               :plan_request,
               %{request: ctx.request.id, scenarios: [%{"id" => id, "tests" => ["nope"]}]},
               ctx
             )

    assert Exception.message(error) =~ "is not a test id"

    # The request names no spec, so it has no scenario to reword.
    assert {:error, error} =
             run(
               :plan_request,
               %{
                 request: ctx.request.id,
                 scenarios: [
                   %{"kind" => "reworded", "scenario" => Ecto.UUID.generate(), "text" => "x"}
                 ]
               },
               ctx
             )

    assert Exception.message(error) =~ "names no spec"

    # A refusal links nothing either.
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "orders-out"})

    assert {:error, _} =
             run(
               :plan_request,
               %{
                 request: ctx.request.id,
                 decisions: "Change orders-out.",
                 pipelines: [pipeline.id],
                 scenarios: [
                   %{"kind" => "reworded", "scenario" => Ecto.UUID.generate(), "text" => "x"}
                 ]
               },
               ctx
             )

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.actor, ctx.request.id)
    refute "orders-out" in Enum.map(request.links, & &1.target_name)
    assert request.decisions == nil

    assert {:ok, %{scenario_changes: []}} =
             run(
               :plan_request,
               %{request: ctx.request.id, scenarios: [%{"id" => id, "drop" => true}]},
               ctx
             )
  end

  test "pipeline revisions are linked to a task, listed both ways and unlinked", ctx do
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "orders-in"})

    {:ok, %{id: task_id}} =
      run(:add_task, %{title: "Take orders in", request: ctx.request.id}, ctx)

    assert {:ok, %{pipelines: [%{pipeline: "orders-in", revisions: [1]}]}} =
             run(:link_pipeline_change, %{task: task_id, pipeline: "orders-in", from: 1}, ctx)

    assert {:ok, %{pipelines: [%{revisions: [1], compare: %{from: 0, to: 1}}]}} =
             run(:list_pipeline_changes, %{task: task_id}, ctx)

    assert {:ok, %{revisions: [%{revision: 1, tasks: [%{task: ^task_id, how: :by_hand}]}]}} =
             run(:list_pipeline_changes, %{pipeline: pipeline.id}, ctx)

    assert {:ok, %{unlinked: 1, pipelines: []}} =
             run(:unlink_pipeline_change, %{task: task_id, pipeline: pipeline.id, from: 1}, ctx)

    assert {:error, _} =
             run(
               :link_pipeline_change,
               %{task: task_id, pipeline: "orders-in", from: 2, to: 1},
               ctx
             )

    # No revision the pipeline has not had yet.
    assert {:error, error} =
             run(
               :link_pipeline_change,
               %{task: task_id, pipeline: "orders-in", from: 1, to: 40},
               ctx
             )

    assert Exception.message(error) =~ "at revision 1"
    assert {:ok, %{pipelines: []}} = run(:list_pipeline_changes, %{task: task_id}, ctx)

    assert {:error, _} = run(:list_pipeline_changes, %{}, ctx)
  end
end
