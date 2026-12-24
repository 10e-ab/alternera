defmodule Alternera.Mcp.WorkToolsTest do
  @moduledoc """
  The work MCP tools (plan 072 phase 5): tasks added and listed by
  request, given to a person by name or to the assistant; the assistant
  starting and finishing its task from its conversation key; and the
  builder's plan of a request.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Mcp.WorkTools
  alias Alternera.PipelineFactory
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest
  alias AlterneraWeb.RequestLive.Builder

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

  test "plan_request checks sections and sets the estimate", ctx do
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "orders"})
    pipeline_id = to_string(pipeline.id)

    assert {:ok,
            %{
              review: %{"request" => %{"state" => "checked"}},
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

    # The hand-over draft goes into Hand over's message field, unsent.
    assert {:ok, %{handover: "It **runs**."}} =
             run(:plan_request, %{request: ctx.request.id, handover: "It **runs**."}, ctx)

    assert {:error, error} =
             run(:plan_request, %{request: ctx.request.id, checked: ["nonsense"]}, ctx)

    assert Exception.message(error) =~ "Unknown sections"
  end

  test "checks that are not the shape Hand over reads are refused", ctx do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.actor, ctx.request.id)

    good = %{
      "line" => "The order is in the ERP",
      "test_ids" => [],
      "note" => "40 orders",
      "verdict" => nil,
      "holds" => true
    }

    assert {:ok, _} = Submissions.plan(request, ctx.actor, %{checks: [good]})

    for bad <- [
          [Map.put(good, "holds", "yes")],
          [Map.put(good, "test_ids", ["not-a-uuid"])],
          [Map.put(good, "line", " ")],
          [Map.put(good, "extra", 1)],
          [Map.delete(good, "note")],
          [good, good]
        ] do
      assert {:error, error} = Submissions.plan(request, ctx.actor, %{checks: bad})
      assert Exception.message(error) =~ "check"
    end
  end

  test "plan_request sets what checks a line of What should happen", ctx do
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

    # A test of a pipeline the request does not link is refused.
    assert {:error, error} =
             run(
               :plan_request,
               %{
                 request: ctx.request.id,
                 checks: [%{"line" => "The order is in the ERP", "tests" => [test_id]}]
               },
               ctx
             )

    assert Exception.message(error) =~ "not a test of a pipeline linked to this request"

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.actor, ctx.request.id)
    {:ok, _link} = Submissions.link(request, ctx.actor, :pipeline, pipeline.id)

    assert {:ok, %{checks: [check]}} =
             run(
               :plan_request,
               %{
                 request: ctx.request.id,
                 checks: [
                   %{
                     "line" => "The order is in the ERP within a minute",
                     "tests" => [test_id],
                     "note" => "40 orders in the test environment",
                     "verdict" => "Not on Sundays 02 to 04",
                     "holds" => false
                   }
                 ]
               },
               ctx
             )

    assert check == %{
             "line" => "The order is in the ERP within a minute",
             "test_ids" => [test_id],
             "note" => "40 orders in the test environment",
             "verdict" => "Not on Sundays 02 to 04",
             # Version 0: the request was put straight into submitted.
             "version" => nil,
             "holds" => false
           }

    # The assistant reads them back with the request.
    assert {:ok, %{checks: [%{"line" => "The order is in the ERP within a minute"}]}} =
             Alternera.Mcp.IntakeTools
             |> Ash.ActionInput.for_action(:get_request, %{request: ctx.request.id},
               actor: ctx.actor,
               tenant: ctx.tenant.id
             )
             |> Ash.run_action()

    # The assistant's check says so; Hand over shows it.
    assert {:ok, %{checks: [%{"by" => "assistant", "note" => "Tried by hand"}]}} =
             run(
               :plan_request,
               %{
                 request: ctx.request.id,
                 checks: [
                   %{
                     "line" => "The order is in the ERP within a minute",
                     "note" => "Tried by hand"
                   }
                 ]
               },
               ctx,
               as_assistant(ctx.actor)
             )

    assert Builder.checked_by(
             %{"note" => "Tried by hand", "by" => "assistant"},
             %{}
           ) == "Tried by hand (set by the assistant)"

    # A note alone is a check: the Result points at it, not "Not checked".
    assert Builder.check_pill(%{"note" => "Tried by hand"}, %{}) ==
             {"gray", "See the note"}

    assert Builder.check_pill(%{}, %{}) == {"gray", "Not checked"}

    # A check with nothing in it clears the line's.
    assert {:ok, %{checks: []}} =
             run(
               :plan_request,
               %{
                 request: ctx.request.id,
                 checks: [%{"line" => "The order is in the ERP within a minute"}]
               },
               ctx
             )

    assert {:error, error} =
             run(
               :plan_request,
               %{request: ctx.request.id, checks: [%{"line" => "x", "tests" => ["nope"]}]},
               ctx
             )

    assert Exception.message(error) =~ "is not a test id"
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
