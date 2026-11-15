defmodule AlterneraProxyWeb.PipelinesLive.SchedulesTabLiveTest do
  @moduledoc """
  The Schedules tab follows writes without a Refresh
  (`PipelinesLive.ScheduleUpdates`): a runner's state write
  (`Schedules.State.flush/5`, announced on `State.topic/1`) and a schedule
  saved elsewhere reach an open tab, gathered into one read. And a consume
  schedule's collapsed row says how the consumer is doing
  (`SchedulesTab.consumer_health/2`), in words and in colours readable with
  red-green colour blindness.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules.State
  alias AlterneraProxy.Pipelines.ScheduleState
  alias AlterneraProxyWeb.PipelinesLive.SchedulesTab
  alias AlterneraProxyWeb.PipelinesLive.ScheduleUpdates

  @tab_path "/pipelines?pipelines_tab=schedules"

  setup %{conn: conn} do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :pipeline_schedules, true))

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    proxy_user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Nightly", private: true})

    {:ok,
     conn: log_in_user(conn, user), tenant: tenant, proxy_user: proxy_user, pipeline: pipeline}
  end

  defp schedule!(ctx, attrs \\ %{}) do
    Schedule
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "s#{System.unique_integer([:positive])}",
          pipeline_id: ctx.pipeline.id,
          proxy_user_id: ctx.proxy_user.id,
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

  defp row(schedule), do: "[data-row-id='#{schedule.id}'] > .main-row-content"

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
    schedule = schedule!(ctx)
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, State.topic(ctx.tenant.id))

    assert State.flush(schedule.id, ctx.tenant.id, failed_run(), 1, 0) == :ok
    assert_receive {:schedule_state_changed, tenant_id, schedule_id}
    assert {tenant_id, schedule_id} == {ctx.tenant.id, schedule.id}
  end

  test "an open tab shows a runner's write without a Refresh", ctx do
    schedule = schedule!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#{row(schedule)} [data-col-id=last-run]", "Never")

    :ok = State.flush(schedule.id, ctx.tenant.id, failed_run(), 1, 0)

    assert_eventually(fn -> has_element?(view, "#{row(schedule)} [data-outcome=failed]") end,
      timeout: 5_000
    )
  end

  test "a schedule saved elsewhere shows in an open tab", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    assert has_element?(view, "#pipelines-schedules-empty")

    schedule = schedule!(ctx, %{name: "made-elsewhere"})

    assert_eventually(fn -> has_element?(view, row(schedule), "made-elsewhere") end,
      timeout: 5_000
    )
  end

  describe "a consumer's health in its collapsed row" do
    defp consumer!(ctx, state) do
      schedule =
        schedule!(ctx, %{
          mode: :consume,
          interval_ms: nil,
          source: "memory_queue",
          source_settings: %{"queue" => "orders"},
          notify_after_failures: 3
        })

      # Switched on as a seed: no runner starts, so the seeded state stands.
      schedule = Ash.Seed.update!(schedule, %{enabled: true})

      if state,
        do:
          Ash.Seed.seed!(
            ScheduleState,
            Map.merge(%{schedule_id: schedule.id, tenant_id: ctx.tenant.id}, state)
          )

      schedule
    end

    defp health(view, schedule), do: {view, "#pipelines-schedule-health-#{schedule.id}"}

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

      for {schedule, state, word, colour, detail} <- [
            {waiting, "waiting", "Waiting", "gray", "nothing received"},
            {acking, "acking", "Acking", "sky", "last received"},
            {retrying, "retrying", "Retrying", "orange", "2 in a row"},
            {paused, "paused", "Paused", "orange", "7 retried in a row"},
            {failing, "source_failing", "Source failing", "orange", "12 in a row"}
          ] do
        {view, cell} = health(view, schedule)
        assert has_element?(view, "#{cell} [data-health=#{state}]", word)
        assert has_element?(view, cell, detail)
        assert SchedulesTab.consumer_health(schedule, state_of(schedule)).colour == colour
      end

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
      assert SchedulesTab.consumer_health(off, state_of(off)).colour == "gray"
    end

    test "the worst node that runs it speaks for a spread consumer; a gone node does not", ctx do
      here = Atom.to_string(node())

      schedule =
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

      state = state_of(schedule)

      assert %{state: :paused, in_row: 7} =
               SchedulesTab.consumer_health(schedule, state, [node(), :"other@127.0.0.1"])

      # Only this node is in the cluster: its counts, not the others'.
      assert %{state: :acking} = SchedulesTab.consumer_health(schedule, state, [node()])

      # No node of the cluster has counts: the schedule's own, the last writer's.
      assert %{state: :acking} = SchedulesTab.consumer_health(schedule, state, [:"x@127.0.0.1"])
    end

    test "an interval schedule keeps its last run", ctx do
      schedule = schedule!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      refute has_element?(view, "#pipelines-schedule-health-#{schedule.id}")
      assert has_element?(view, "#{row(schedule)} [data-col-id=last-run]", "Never")
    end

    defp state_of(schedule) do
      case Ash.get(ScheduleState, schedule.id, authorize?: false) do
        {:ok, state} -> state
        {:error, _none} -> nil
      end
    end
  end

  describe "gathering" do
    defp socket(assigns),
      do: %Phoenix.LiveView.Socket{assigns: Map.put(assigns, :__changed__, %{})}

    test "arms one read for the shown tab and its own tenant only, joining what it heard" do
      shown = socket(%{tenant_id: "t1", active_tab: "schedules"})

      armed = ScheduleUpdates.heard(shown, "t1", "s1")
      assert armed.assigns.schedule_updates_armed == MapSet.new(["s1"])
      assert_receive :schedule_updates_due, ScheduleUpdates.coalesce_ms() + 500

      # Armed already: a second message joins the read, and arms no other.
      armed = ScheduleUpdates.heard(armed, "t1", "s2")
      assert armed.assigns.schedule_updates_armed == MapSet.new(["s1", "s2"])
      assert ScheduleUpdates.heard(armed, "t1", :all).assigns.schedule_updates_armed == :all
      refute_receive :schedule_updates_due, ScheduleUpdates.coalesce_ms() + 200

      refute Map.has_key?(
               ScheduleUpdates.heard(shown, "t2", "s1").assigns,
               :schedule_updates_armed
             )

      other_tab = socket(%{tenant_id: "t1", active_tab: "pipelines"})

      refute Map.has_key?(
               ScheduleUpdates.heard(other_tab, "t1", "s1").assigns,
               :schedule_updates_armed
             )
    end

    test "the read disarms" do
      armed =
        socket(%{tenant_id: "t1", active_tab: "pipelines", schedule_updates_armed: :all})

      assert ScheduleUpdates.due(armed).assigns.schedule_updates_armed == nil
    end
  end

  test "a state write alone reads just that schedule's state", ctx do
    written = schedule!(ctx)
    other = schedule!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    # Seeded, not announced: only a full read would show it.
    Ash.Seed.seed!(ScheduleState, %{
      schedule_id: other.id,
      tenant_id: ctx.tenant.id,
      last_runs: [%{"outcome" => "failed", "at" => "2026-11-15T09:00:00Z"}]
    })

    :ok = State.flush(written.id, ctx.tenant.id, failed_run(), 1, 0)

    assert_eventually(fn -> has_element?(view, "#{row(written)} [data-outcome=failed]") end,
      timeout: 5_000
    )

    assert has_element?(view, "#{row(other)} [data-col-id=last-run]", "Never")
  end
end
