defmodule Alternera.Mcp.SimulationToolsTest do
  @moduledoc """
  The simulation tools (`Mcp.SimulationTools`): what they answer, what they
  refuse and who may call them, and the card the assistant's user sees before a
  run starts (`Assistant.SimulationCard`). Running is `Simulator.RunTest`'s.
  """
  use Alternera.DataCase, async: true

  import Alternera.SimulatorFixtures
  import Alternera.TestHelpers, only: [member_with_key: 2]

  alias Alternera.Assistant.RequestWork
  alias Alternera.Assistant.SimulationCard
  alias Alternera.Mcp.SimulationTools
  alias Alternera.SystemActor
  alias Alternera.Testing.SimulationRun

  setup do
    ctx = simulating()
    actor = %{member_with_key(ctx.tenant, :developer) | current_tenant_id: ctx.tenant.id}
    Map.put(ctx, :actor, actor)
  end

  defp call(ctx, action, args \\ %{}, actor \\ nil) do
    SimulationTools
    |> Ash.ActionInput.for_action(action, args,
      actor: actor || ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.run_action()
  end

  defp message({:error, error}), do: Exception.message(error)

  defp stored_run(ctx, simulation, attrs) do
    opts = [actor: SystemActor.new(), tenant: ctx.tenant.id]
    {finish, attrs} = Map.split(attrs, [:status, :totals, :stop_reason])

    %{
      tenant_id: ctx.tenant.id,
      simulation_id: simulation.id,
      started_by_id: ctx.developer.id,
      started_at: DateTime.utc_now(),
      node: "elsewhere@test",
      setup: %{}
    }
    |> Map.merge(attrs)
    |> SimulationRun.create!(opts)
    |> Ash.Changeset.for_update(:record, Map.merge(%{status: :completed}, finish), opts)
    |> Ash.update!()
  end

  test "a simulation is made from names, read back and changed a part at a time", ctx do
    saved =
      saved_request(ctx, "https://shop.example.com/orders?key=hush", %{name: "Create order"})

    mock(ctx, %{name: "Shop answers"})

    assert {:ok, %{saved_requests: [listed]}} = call(ctx, :list_saved_requests)
    assert %{name: "Create order", method: "GET", host: "shop.example.com"} = listed
    refute inspect(listed) =~ "hush"

    assert {:ok, made} =
             call(ctx, :save_simulation, %{
               name: "Morning",
               runs_for_minutes: 2.0,
               requests: [%{"saved_request" => "Create order", "rate" => 5, "per" => "second"}],
               rules: [
                 %{"host" => "shop.example.com", "answer" => "mock", "mocks" => ["Shop answers"]}
               ]
             })

    assert %{requests_per_minute: 300.0, requests_in_all: 600, runs_for_seconds: 120} = made
    assert [%{saved_request: "Create order", rate: 5, per: "second"}] = made.sent
    assert [%{host: "shop.example.com", mocks: ["Shop answers"]}] = made.rules
    refute Map.has_key?(made, :warnings)
    # The test node serves no door, so it could not send it.
    assert [reason] = made.cannot_start
    assert reason =~ "cannot be sent from this node"

    # What is not given stays.
    assert {:ok, changed} =
             call(ctx, :save_simulation, %{simulation: "Morning", stop_at_failed_percent: 20})

    assert changed.stop_at_failed_percent == 20
    assert changed.sent == made.sent

    assert {:ok, %{simulations: [%{name: "Morning", id: id}]}} = call(ctx, :list_simulations)

    assert {:ok, %{id: ^id, sent: [%{saved_request_id: saved_id}]}} =
             call(ctx, :get_simulation, %{simulation: id})

    assert saved_id == saved.id
  end

  test "a request nothing answers and a host not allowed are said before a run", ctx do
    saved_request(ctx, "https://shop.example.com/orders", %{name: "Create order"})
    requests = [%{"saved_request" => "Create order", "rate" => 1, "per" => "minute"}]

    assert {:ok, %{warnings: [warning]}} =
             call(ctx, :save_simulation, %{name: "Bare", requests: requests})

    assert warning =~ "No rule covers"
    assert warning =~ "shop.example.com"

    rules = [%{"host" => "shop.example.com", "answer" => "real"}]

    assert {:ok, %{warnings: [warning]}} =
             call(ctx, :save_simulation, %{simulation: "Bare", rules: rules})

    assert warning =~ "shop.example.com is not an allowed host"
    allow_host(ctx, "shop.example.com")
    assert {:ok, read} = call(ctx, :get_simulation, %{simulation: "Bare"})
    refute Map.has_key?(read, :warnings)
  end

  test "what it cannot save is named, and saves nothing", ctx do
    saved_request(ctx, "https://shop.example.com/", %{name: "Ping"})
    save = fn args -> message(call(ctx, :save_simulation, args)) end

    assert save.(%{runs_for_minutes: 1.0}) =~ "needs a name"
    # The rate is the user's to say.
    assert save.(%{name: "A", requests: [%{"saved_request" => "Ping"}]}) =~
             "Request 1: needs rate, per"

    assert save.(%{
             name: "A",
             requests: [%{"saved_request" => "Pong", "rate" => 1, "per" => "minute"}]
           }) =~ "Pong"

    assert save.(%{name: "A", rules: [%{"hosts" => "a.example.com", "answer" => "real"}]}) =~
             "Rule 1: hosts is not taken"

    assert {:ok, %{simulations: []}} = call(ctx, :list_simulations)
  end

  test "a run's result is told in names", ctx do
    simulation = simulation(ctx, %{name: "Morning"})
    assert message(call(ctx, :get_simulation_run, %{run: "Morning"})) =~ "has not been run"

    sent_to = %{
      "method" => "POST",
      "host" => "shop.example.com",
      "calls" => 10,
      "failed" => 4,
      "answered_by" => "r1"
    }

    run =
      stored_run(ctx, simulation, %{
        status: :failing,
        stop_reason: "Too many failed.",
        setup: %{
          "name" => "Morning",
          "sent" => [%{"id" => "a", "name" => "Create order", "method" => "POST"}],
          "answers" => [%{"id" => "r1", "answer" => "mock", "mocks" => ["Shop answers"]}],
          "rest_mocks" => []
        },
        totals: %{
          "sent" => 10,
          "failed" => 4,
          "rows" => [
            %{
              "id" => "a",
              "sent" => 10,
              "failed" => 4,
              "statuses" => %{"200" => 6, "500" => 4},
              "sent_to" => [sent_to],
              "led_to" => [%{sent_to | "host" => "pay.example.com", "answered_by" => "rest"}]
            }
          ]
        }
      })

    assert {:ok, result} = call(ctx, :get_simulation_run, %{run: "Morning"})
    assert %{id: id, status: :failing, why_it_ended: "Too many failed."} = result
    assert id == run.id
    assert [%{row: "Create order", statuses: %{"500" => 4}} = row] = result.rows
    assert [%{host: "shop.example.com", answered_by: "mock Shop answers"}] = row.answered
    assert [%{host: "pay.example.com", answered_by: "nothing"}] = row.led_to

    assert {:ok, %{runs: [%{id: ^id, sent: 10, failed: 4}]}} =
             call(ctx, :list_simulation_runs, %{simulation: "Morning"})

    assert message(call(ctx, :stop_simulation_run, %{run: id})) =~ "over already"
  end

  test "a log viewer reads and changes nothing", ctx do
    simulation(ctx, %{name: "Morning"})
    viewer = %{member_with_key(ctx.tenant, :log_viewer) | current_tenant_id: ctx.tenant.id}
    assert {:ok, %{simulations: [_one]}} = call(ctx, :list_simulations, %{}, viewer)

    for {action, args} <- [
          save_simulation: %{name: "B"},
          start_simulation: %{simulation: "Morning"},
          stop_simulation_run: %{run: Ecto.UUID.generate()}
        ] do
      assert {:error, %Ash.Error.Forbidden{}} = call(ctx, action, args, viewer)
    end
  end

  test "a start is asked for each time, on a card that says the load and who answers", ctx do
    assert RequestWork.always_asks?(nil, "start_simulation", %{"simulation" => "Morning"})
    saved = saved_request(ctx, "https://shop.example.com/")

    simulation(ctx, %{
      name: "Morning",
      duration_seconds: 120,
      send_rows: [send_row(saved, %{"rate" => 5})],
      answer_rules: [rule("r", "real", %{"host_pattern" => "shop.example.com"})]
    })

    assert {title, sends, %{content: answered}} =
             SimulationCard.details(ctx.tenant.id, %{"simulation" => "Morning"})

    assert title =~ "Morning"
    assert sends == "5 a second for 2 minutes, 600 requests"
    assert answered =~ "Real system: shop.example.com"
    assert SimulationCard.details(ctx.tenant.id, %{"simulation" => "Evening"}) == nil
  end
end
