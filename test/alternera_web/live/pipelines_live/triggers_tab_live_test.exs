defmodule AlterneraWeb.PipelinesLive.TriggersTabLiveTest do
  @moduledoc """
  The Triggers tab follows writes without a Refresh
  (`PipelinesLive.TriggerUpdates`): a runner's state write
  (`Triggers.State.flush/5`, announced on `State.topic/1`) and a trigger
  saved elsewhere reach an open tab, gathered into one read. And a consume
  trigger's collapsed row says how the consumer is doing
  (`TriggersTab.consumer_health/2`), in words and in colours readable with
  red-green colour blindness.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.TriggerState
  alias AlterneraWeb.PipelinesLive.TriggersTab
  alias AlterneraWeb.PipelinesLive.TriggerUpdates

  @tab_path "/pipelines?pipelines_tab=triggers"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    client = create_client(tenant, %{pipelines_may_act_as: true})
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Nightly", private: true})

    {:ok, conn: log_in_user(conn, user), tenant: tenant, client: client, pipeline: pipeline}
  end

  defp trigger!(ctx, attrs \\ %{}) do
    Trigger
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "s#{System.unique_integer([:positive])}",
          pipeline_id: ctx.pipeline.id,
          as_client_id: ctx.client.id,
          mode: :interval,
          interval_ms: 60_000,
          inputs: %{}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  defp row(trigger), do: "[data-row-id='#{trigger.id}'] > .main-row-content"

  defp failed_run do
    State.add_run(State.empty(), %{
      outcome: :failed,
      at: DateTime.utc_now(),
      duration_ms: 3,
      error: "upstream said no",
      exchange_id: nil
    })
  end

  test "a state write is announced on the tenant's state topic", ctx do
    trigger = trigger!(ctx)
    Phoenix.PubSub.subscribe(Alternera.PubSub, State.topic(ctx.tenant.id))

    assert State.flush({trigger.id, nil}, ctx.tenant.id, failed_run(), 1, 0) == :ok
    assert_receive {:trigger_state_changed, tenant_id, trigger_id}
    assert {tenant_id, trigger_id} == {ctx.tenant.id, trigger.id}
  end

  test "an open tab shows a runner's write without a Refresh", ctx do
    trigger = trigger!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#{row(trigger)} [data-col-id=last-run]", "Never")

    :ok = State.flush({trigger.id, nil}, ctx.tenant.id, failed_run(), 1, 0)

    assert_eventually(
      fn -> assert has_element?(view, "#{row(trigger)} [data-outcome=failed]") end,
      timeout: 5_000
    )
  end

  test "a trigger saved elsewhere shows in an open tab", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    assert has_element?(view, "#pipelines-triggers-empty")

    trigger = trigger!(ctx, %{name: "made-elsewhere"})

    assert_eventually(fn -> assert has_element?(view, row(trigger), "made-elsewhere") end,
      timeout: 5_000
    )
  end

  describe "a consumer's health in its collapsed row" do
    defp consumer!(ctx, state) do
      trigger =
        trigger!(ctx, %{
          mode: :source,
          interval_ms: nil,
          source: "memory_queue",
          source_settings: %{"queue" => "orders"},
          notify_after_failures: 3
        })

      # Switched on as a seed: no runner starts, so the seeded state stands.
      trigger = Ash.Seed.update!(trigger, %{enabled: true})

      if state,
        do:
          Ash.Seed.seed!(
            TriggerState,
            Map.merge(%{trigger_id: trigger.id, tenant_id: ctx.tenant.id}, state)
          )

      trigger
    end

    defp health(view, trigger), do: {view, "#pipelines-trigger-health-#{trigger.id}"}

    test "every state, worst first, in words and colour", ctx do
      received_at = ~U[2026-11-15 09:00:00Z]

      waiting = consumer!(ctx, nil)
      acking = consumer!(ctx, %{received: 4, acked: 4, last_received_at: received_at})

      retrying =
        consumer!(ctx, %{
          received: 4,
          retried: 2,
          message_failures_in_row: 2,
          last_received_at: received_at
        })

      paused =
        consumer!(ctx, %{
          received: 9,
          retried: 7,
          message_failures_in_row: 7,
          last_received_at: received_at
        })

      failing =
        consumer!(ctx, %{
          failures_in_row: 12,
          message_failures_in_row: 7,
          last_consumer_error: "QueueDoesNotExist: no such queue",
          last_consumer_error_at: received_at
        })

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      for {trigger, state, word, colour, detail} <- [
            {waiting, "waiting", "Waiting", "gray", "nothing received"},
            {acking, "acking", "Acking", "sky", "last received"},
            {retrying, "retrying", "Retrying", "orange", "2 in a row"},
            {paused, "paused", "Paused", "orange", "7 retried in a row"},
            {failing, "source_failing", "Source failing", "orange", "12 in a row"}
          ] do
        {view, cell} = health(view, trigger)
        assert has_element?(view, "#{cell} [data-health=#{state}]", word)
        assert has_element?(view, cell, detail)
        assert TriggersTab.consumer_health(trigger, state_of(trigger)).colour == colour
      end

      # Those in orange are what the sidebar's Failing keeps.
      assert has_element?(view, "#triggers-quick-failing .tabular-nums", "3")

      {view, cell} = health(view, failing)

      assert has_element?(
               view,
               "#{cell}[title='Last source error: QueueDoesNotExist: no such queue']"
             )

      # The row no longer says Never for a consumer whose source fails.
      refute has_element?(view, "#{row(failing)} [data-col-id=last-run]", "Never")
    end

    test "a consumer switched off says Off, whatever its runners last counted", ctx do
      off =
        consumer!(ctx, %{
          failures_in_row: 12,
          last_received_at: ~U[2026-11-15 09:00:00Z]
        })

      off = Ash.Seed.update!(off, %{enabled: false})
      never = Ash.Seed.update!(consumer!(ctx, nil), %{enabled: false})

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      {view, cell} = health(view, off)
      assert has_element?(view, "#{cell} [data-health=off]", "Off")
      assert has_element?(view, cell, "last received")
      {view, cell} = health(view, never)
      assert has_element?(view, cell, "nothing received")
      assert TriggersTab.consumer_health(off, state_of(off)).colour == "gray"
    end

    test "the worst node that runs it speaks for a spread consumer; a gone node does not", ctx do
      here = Atom.to_string(node())

      trigger =
        consumer!(ctx, %{
          received: 9,
          last_received_at: ~U[2026-11-15 09:00:00Z],
          # The last writer acks; another node is paused, a third is gone.
          message_failures_in_row: 0,
          in_row_by_node: %{
            here => [0, 0],
            "other@127.0.0.1" => [0, 7],
            "gone@127.0.0.1" => [5, 0]
          }
        })

      state = state_of(trigger)

      assert %{state: :paused, in_row: 7} =
               TriggersTab.consumer_health(trigger, state, [node(), :"other@127.0.0.1"])

      # Only this node is in the cluster: its counts, not the others'.
      assert %{state: :acking} = TriggersTab.consumer_health(trigger, state, [node()])

      # No node of the cluster has counts: the trigger's own, the last writer's.
      assert %{state: :acking} = TriggersTab.consumer_health(trigger, state, [:"x@127.0.0.1"])
    end

    test "an interval trigger keeps its last run", ctx do
      trigger = trigger!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      refute has_element?(view, "#pipelines-trigger-health-#{trigger.id}")
      assert has_element?(view, "#{row(trigger)} [data-col-id=last-run]", "Never")
    end

    defp state_of(trigger) do
      case Ash.get(
             TriggerState,
             %{
               trigger_id: trigger.id,
               environment_id: Unit.live_uuid()
             },
             authorize?: false
           ) do
        {:ok, state} -> state
        {:error, _none} -> nil
      end
    end
  end

  describe "gathering" do
    defp socket(assigns),
      do: %Phoenix.LiveView.Socket{assigns: Map.put(assigns, :__changed__, %{})}

    test "arms one read for the shown tab and its own tenant only, joining what it heard" do
      shown = socket(%{tenant_id: "t1", active_tab: "triggers"})

      armed = TriggerUpdates.heard(shown, "t1", "s1")
      assert armed.assigns.trigger_updates_armed == MapSet.new(["s1"])
      assert_receive :trigger_updates_due, TriggerUpdates.coalesce_ms() + 500

      # Armed already: a second message joins the read, and arms no other.
      armed = TriggerUpdates.heard(armed, "t1", "s2")
      assert armed.assigns.trigger_updates_armed == MapSet.new(["s1", "s2"])
      assert TriggerUpdates.heard(armed, "t1", :all).assigns.trigger_updates_armed == :all
      refute_receive :trigger_updates_due, TriggerUpdates.coalesce_ms() + 200

      refute Map.has_key?(
               TriggerUpdates.heard(shown, "t2", "s1").assigns,
               :trigger_updates_armed
             )

      other_tab = socket(%{tenant_id: "t1", active_tab: "pipelines"})

      refute Map.has_key?(
               TriggerUpdates.heard(other_tab, "t1", "s1").assigns,
               :trigger_updates_armed
             )
    end

    test "the read disarms" do
      armed =
        socket(%{tenant_id: "t1", active_tab: "pipelines", trigger_updates_armed: :all})

      assert TriggerUpdates.due(armed).assigns.trigger_updates_armed == nil
    end
  end

  test "a state write alone reads just that trigger's state", ctx do
    written = trigger!(ctx)
    other = trigger!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    # Seeded, not announced: only a full read would show it.
    Ash.Seed.seed!(TriggerState, %{
      trigger_id: other.id,
      tenant_id: ctx.tenant.id,
      last_runs: [%{"outcome" => "failed", "at" => "2026-11-15T09:00:00Z"}]
    })

    :ok = State.flush({written.id, nil}, ctx.tenant.id, failed_run(), 1, 0)

    assert_eventually(
      fn -> assert has_element?(view, "#{row(written)} [data-outcome=failed]") end,
      timeout: 5_000
    )

    assert has_element?(view, "#{row(other)} [data-col-id=last-run]", "Never")
  end

  describe "the sidebar's quick filters" do
    test "failing and off narrow the table, and follow a runner's write", ctx do
      on = Ash.Seed.update!(trigger!(ctx), %{enabled: true})
      off = trigger!(ctx)
      waiting = consumer!(ctx, nil)

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      for {kind, count} <- [all: 3, failing: 0, off: 1],
          do: assert(has_element?(view, "#triggers-quick-#{kind} .tabular-nums", "#{count}"))

      assert has_element?(view, "#triggers-quick-failing[disabled]")

      :ok = State.flush({on.id, nil}, ctx.tenant.id, failed_run(), 1, 0)
      # One that is off is not failing, whatever its last run.
      :ok = State.flush({off.id, nil}, ctx.tenant.id, failed_run(), 1, 0)

      assert_eventually(
        fn -> assert has_element?(view, "#triggers-quick-failing .tabular-nums", "1") end,
        timeout: 5_000
      )

      view |> element("#triggers-quick-failing") |> render_click()
      assert assert_patch(view) =~ "triggers_show=failing"
      assert has_element?(view, "#triggers-quick-failing[aria-pressed=true]")
      assert has_element?(view, row(on))
      refute has_element?(view, row(off))
      refute has_element?(view, row(waiting))
    end

    test "one that leaves nothing says so and shows all again", ctx do
      trigger = trigger!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path <> "&triggers_show=failing")
      assert has_element?(view, "#pipelines-triggers-none-left", "No trigger is failing.")

      view |> element("#pipelines-triggers-none-left button") |> render_click()
      refute assert_patch(view) =~ "triggers_show"
      assert has_element?(view, row(trigger))
    end

    test "failing is the last run's, off is the switch's", ctx do
      on = Ash.Seed.update!(trigger!(ctx), %{enabled: true})
      assert TriggersTab.in_view?(on, %{last_runs: [%{"outcome" => "failed"}]}, :failing)
      refute TriggersTab.in_view?(on, %{last_runs: [%{"outcome" => "done"}]}, :failing)
      refute TriggersTab.in_view?(on, nil, :failing)
      refute TriggersTab.in_view?(on, nil, :off)
      assert TriggersTab.in_view?(%{on | enabled: false}, nil, :off)
    end
  end
end
