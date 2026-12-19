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
  alias Alternera.TestHelpers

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
                 flows: [%{"name" => "Order to ERP", "starts_when" => "An order is paid"}]
               },
               ctx
             )

    assert {:error, error} =
             run(:plan_request, %{request: ctx.request.id, checked: ["nonsense"]}, ctx)

    assert Exception.message(error) =~ "Unknown sections"
  end

  test "plan_request sets what checks a line of What should happen", ctx do
    test_id = Ecto.UUID.generate()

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
             "holds" => false
           }

    # The assistant reads them back with the request.
    assert {:ok, %{checks: [%{"line" => "The order is in the ERP within a minute"}]}} =
             Alternera.Mcp.IntakeTools
             |> Ash.ActionInput.for_action(:get_intake, %{intake: ctx.request.id},
               actor: ctx.actor,
               tenant: ctx.tenant.id
             )
             |> Ash.run_action()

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
end
