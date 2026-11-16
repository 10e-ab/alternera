defmodule AlterneraProxyWeb.PipelinesLive.SchedulesTabTest do
  @moduledoc """
  The Schedules tab of the Pipelines page (`/pipelines?pipelines_tab=schedules`,
  `PipelinesLive.SchedulesTab`) and the schedule editor in the Workbench
  (`Workbench.ScheduleItem`): the list with its state, the on/off switch and
  a refused enable, Run now without the licence, delete, New and Edit
  opening the editor, and creating and editing a schedule there; and the
  flow's Schedules sheet (`PipelinesLive.FlowSchedules`).
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules
  alias AlterneraProxy.Pipelines.ScheduleState
  alias AlterneraProxy.Repo
  alias AlterneraProxyWeb.PipelinesLive.SchedulesTab
  alias AlterneraProxyWeb.Workbench.ScheduleItem
  alias AlterneraProxyWeb.WorkbenchLive

  @tab_path "/pipelines?pipelines_tab=schedules"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    proxy_user = create_proxy_user(tenant, %{pipelines_may_act_as: true})

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Queue consumer",
        private: true,
        parameters: [
          %{"name" => "queue", "required" => true, "description" => "The queue to poll"},
          %{"name" => "batch", "required" => false}
        ]
      })

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     user: user,
     proxy_user: proxy_user,
     pipeline: pipeline}
  end

  defp put_features(overrides) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Enum.into(overrides, features))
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
          inputs: %{"queue" => "orders"}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  # A consume schedule over the test-only source `"memory_queue"`
  # (`config/test.exs`), on a pipeline that declares no parameters.
  defp consumer!(ctx, attrs) do
    pipeline =
      insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Order worker", private: true})

    schedule!(
      ctx,
      Map.merge(
        %{
          pipeline_id: pipeline.id,
          mode: :consume,
          interval_ms: nil,
          inputs: %{},
          source: "memory_queue",
          source_settings: %{"queue" => "orders"}
        },
        attrs
      )
    )
  end

  defp reload(schedule), do: Ash.get!(Schedule, schedule.id, authorize?: false)

  defp set_timezone(user, zone) do
    Ash.update!(user, %{timezone: zone}, action: :update_preferences, authorize?: false)
  end

  defp row(schedule), do: "[data-row-id='#{schedule.id}'] > .main-row-content"

  describe "the tab" do
    test "is a tab of the Pipelines page, with its help link and an empty state", ctx do
      put_features(pipeline_schedules: true)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#pipelines-schedules-tab a[data-help-topic=pipeline_schedules]")
      assert has_element?(view, "#pipelines-schedules-empty")
      assert has_element?(view, "#pipelines-schedules-empty-new")
      refute has_element?(view, "#pipelines-schedules-unlicensed")
      refute has_element?(view, "#pipelines-filter-form")
    end

    test "lists a schedule with its pipeline, timing, last run and counters", ctx do
      schedule = schedule!(ctx, %{name: "orders-consumer"})

      Ash.Seed.seed!(ScheduleState, %{
        schedule_id: schedule.id,
        tenant_id: ctx.tenant.id,
        started: 4,
        done: 2,
        empty: 1,
        failed: 1,
        skipped: 3,
        failures_in_row: 1,
        lease_node: "node-a@host",
        lease_expires_at: DateTime.add(DateTime.utc_now(), 60, :second),
        last_runs: [
          %{
            "at" => DateTime.to_iso8601(DateTime.utc_now()),
            "outcome" => "failed",
            "duration_ms" => 12,
            "error" => "queue unreachable",
            "exchange_id" => nil
          },
          %{
            "at" => DateTime.to_iso8601(DateTime.utc_now()),
            "outcome" => "done",
            "duration_ms" => 1500,
            "error" => nil,
            "exchange_id" => Ecto.UUID.generate()
          }
        ]
      })

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#{row(schedule)} [data-col-id=name]", "orders-consumer")
      assert has_element?(view, "#{row(schedule)} [data-col-id=pipeline]", "Queue consumer")

      assert has_element?(
               view,
               "#pipelines-schedule-pipeline-#{schedule.id}[href='/pipelines/#{schedule.pipeline_id}/flow']",
               "Queue consumer"
             )

      assert has_element?(view, "#{row(schedule)} [data-col-id=timing]", "every 60 s")

      assert has_element?(
               view,
               "#{row(schedule)} [data-col-id=last-run] [data-outcome=failed]",
               "Failed"
             )

      assert has_element?(view, "#{row(schedule)} [data-col-id=done]", "2")
      assert has_element?(view, "#{row(schedule)} [data-col-id=skipped]", "3")
      assert has_element?(view, "#{row(schedule)} [data-col-id=node]", "node-a@host")

      refute has_element?(view, "#pipelines-schedule-details-#{schedule.id}")
      view |> element(row(schedule)) |> render_click()

      assert has_element?(view, "#pipelines-schedule-run-#{schedule.id}-0", "queue unreachable")
      assert has_element?(view, "#pipelines-schedule-run-#{schedule.id}-1 [data-workbench-open]")
      assert has_element?(view, "#pipelines-schedule-details-#{schedule.id} th", "(UTC)")
    end

    # Deleting a pipeline deletes its schedules, so a name is missing when
    # the user cannot read the pipeline: another tenant's, seeded past the
    # checks.
    test "a schedule whose pipeline the user cannot read shows its id, unlinked", ctx do
      elsewhere = insert_pipeline(%{tenant_id: create_tenant().id, name: "Elsewhere"})

      schedule =
        Ash.Seed.seed!(Schedule, %{
          tenant_id: ctx.tenant.id,
          name: "unreadable",
          pipeline_id: elsewhere.id,
          proxy_user_id: ctx.proxy_user.id,
          mode: :interval,
          interval_ms: 60_000
        })

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(
               view,
               "span#pipelines-schedule-pipeline-#{schedule.id}",
               schedule.pipeline_id
             )

      refute has_element?(view, "#{row(schedule)} [data-col-id=pipeline] a")
    end

    test "lists a consume schedule with its source and message counters", ctx do
      schedule = consumer!(ctx, %{name: "orders-in", max_parallel: 4, placement: :spread})
      error_at = ~U[2026-11-14 10:00:00Z]

      Ash.Seed.seed!(ScheduleState, %{
        schedule_id: schedule.id,
        tenant_id: ctx.tenant.id,
        started: 7,
        done: 6,
        failed: 1,
        received: 7,
        acked: 5,
        retried: 1,
        rejected: 1,
        settle_failed: 2,
        polls: 12,
        empty_polls: 9,
        last_polled_at: ~U[2026-11-14 10:30:00Z],
        last_consumer_error: "the queue refused the receive",
        last_consumer_error_at: error_at,
        last_runs: [
          %{
            "at" => DateTime.to_iso8601(DateTime.utc_now()),
            "outcome" => "done",
            "duration_ms" => 12,
            "message_id" => "m-1",
            "receive_count" => 1,
            "verdict" => "ack"
          }
        ]
      })

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#{row(schedule)} [data-col-id=timing]", "Consume")

      assert has_element?(
               view,
               "#{row(schedule)} [data-col-id=timing]",
               "Memory queue, 4 messages at once, spread"
             )

      assert has_element?(
               view,
               "#pipelines-schedule-messages-#{schedule.id}",
               "7 deliveries, 5 acked, 1 retried, 1 rejected, 2 not settled"
             )

      # The column truncates the line; its title keeps all of it.
      assert has_element?(
               view,
               "#pipelines-schedule-messages-#{schedule.id}[title='7 deliveries, 5 acked, 1 retried, 1 rejected, 2 not settled']"
             )

      refute has_element?(view, "#pipelines-schedule-run-#{schedule.id}")

      view |> element(row(schedule)) |> render_click()

      assert has_element?(view, "#pipelines-schedule-consumer-#{schedule.id}", "Received")
      assert has_element?(view, "#pipelines-schedule-received-#{schedule.id}", "7 deliveries")

      assert has_element?(
               view,
               "#pipelines-schedule-received-#{schedule.id}[title*='not distinct messages']"
             )

      assert has_element?(view, "#pipelines-schedule-consumer-#{schedule.id}", "Not settled")
      # Polling, told apart from stopped with recording off.
      assert has_element?(view, "#pipelines-schedule-polls-#{schedule.id}", "12")
      assert has_element?(view, "#pipelines-schedule-polls-#{schedule.id}", "(9 empty)")
      assert has_element?(view, "#pipelines-schedule-last-poll-#{schedule.id}", "2026-11-14")

      assert has_element?(
               view,
               "span#pipelines-schedule-source-calls-#{schedule.id}",
               "Not recorded"
             )

      assert has_element?(
               view,
               "#pipelines-schedule-consumer-error-#{schedule.id}",
               "the queue refused the receive"
             )
    end

    test "a consume schedule's timing names its source, slots and placement" do
      schedule = %Schedule{
        mode: :consume,
        source: "memory_queue",
        max_parallel: 1,
        placement: :one_node
      }

      assert SchedulesTab.mode_label(:consume) == "Consume"
      assert SchedulesTab.timing(schedule) == "Memory queue, 1 message at once, one instance"

      assert SchedulesTab.timing(%{schedule | source: "no-such-plugin"}) ==
               "no-such-plugin, 1 message at once, one instance"

      # Messages per poll, when set.
      assert SchedulesTab.timing(%{schedule | batch_size: 10}) ==
               "Memory queue, 10 per poll, 1 message at once, one instance"
    end

    test "a consumer that never polled says so; recorded source calls link to the Monitor",
         ctx do
      schedule = consumer!(ctx, %{name: "recorded-in", record_source_calls: :all})

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      view |> element(row(schedule)) |> render_click()

      assert has_element?(view, "#pipelines-schedule-last-poll-#{schedule.id}", "Never")

      assert has_element?(
               view,
               "a#pipelines-schedule-source-calls-#{schedule.id}[href*='trace_id=#{schedule.id}']",
               "Every call"
             )

      assert SchedulesTab.source_calls_path(schedule) =~ "monitor_tab=http"
    end

    test "the pipeline opens in the Workbench", ctx do
      schedule = schedule!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(
               view,
               "#pipelines-schedule-pipeline-#{schedule.id}[data-workbench-open='pipeline-flow:#{ctx.pipeline.id}']"
             )
    end

    test "a cron schedule's next run is in the user's time zone", ctx do
      put_features(pipeline_schedules: true)
      # Tokyo keeps no summer time, so the hour holds all year.
      set_timezone(ctx.user, "Asia/Tokyo")

      schedule =
        schedule!(ctx, %{mode: :cron, cron: "0 6 * * *", timezone: "Etc/UTC", enabled: true})

      off = schedule!(ctx, %{mode: :cron, cron: "0 6 * * *", timezone: "Etc/UTC"})

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#{row(schedule)} [data-col-id=timing]", "0 6 * * * (Etc/UTC)")
      assert has_element?(view, "#pipelines-schedule-next-#{schedule.id}", "15:00:00")
      assert has_element?(view, "#pipelines-schedule-next-#{schedule.id}", "(JST)")

      # The time headings name the user's zone, as the other tables' do.
      assert has_element?(
               view,
               ".alternera-table-head [data-col-id=last-run]",
               "(JST)"
             )

      {:ok, now, 0} = DateTime.from_iso8601("2026-11-13T10:00:00Z")

      refute has_element?(view, "#pipelines-schedule-next-#{off.id}")

      assert {:ok, [at]} = SchedulesTab.next_runs(schedule, true, 1, now)
      assert DateTime.to_iso8601(at) == "2026-11-14T06:00:00Z"
      assert {:ok, []} = SchedulesTab.next_runs(schedule, false, 1, now)
      assert {:ok, []} = SchedulesTab.next_runs(off, true, 1, now)
      assert {:ok, []} = SchedulesTab.next_runs(schedule!(ctx, %{enabled: true}), true, 1, now)
    end

    test "no next run where schedules are unlicensed", ctx do
      put_features(pipeline_schedules: false)

      schedule =
        schedule!(ctx, %{mode: :cron, cron: "0 6 * * *", timezone: "Etc/UTC", enabled: true})

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#pipelines-schedules-unlicensed")
      refute has_element?(view, "#pipelines-schedule-next-#{schedule.id}")
    end

    test "switches a schedule on", ctx do
      schedule = schedule!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-schedule-enabled-#{schedule.id}") |> render_click()

      assert reload(schedule).enabled
      assert has_element?(view, "#pipelines-schedule-enabled-#{schedule.id}[aria-checked=true]")
    end

    test "a refused enable shows its message", ctx do
      # Past the tenant's max_scheduled_runs (20 by default).
      schedule = schedule!(ctx, %{max_parallel: 50})
      raise_module_level(AlterneraProxyWeb.PipelinesLive.SchedulesTab, :none)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-schedule-enabled-#{schedule.id}") |> render_click()

      refute reload(schedule).enabled
      assert has_element?(view, "#pipelines-schedules-error")
      assert has_element?(view, "#pipelines-schedule-enabled-#{schedule.id}[aria-checked=false]")
    end

    test "Run now on an unlicensed install says why", ctx do
      put_features(pipeline_schedules: false)
      schedule = schedule!(ctx, %{enabled: true})
      raise_module_level(AlterneraProxyWeb.PipelinesLive.SchedulesTab, :none)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#pipelines-schedules-unlicensed")

      view |> element("#pipelines-schedule-run-#{schedule.id}") |> render_click()
      assert has_element?(view, "#pipelines-schedules-error-text", "licensed")
    end

    test "deletes a schedule", ctx do
      schedule = schedule!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-schedule-delete-#{schedule.id}") |> render_click()

      assert [] = Schedule |> Ash.Query.filter(id == ^schedule.id) |> Ash.read!(authorize?: false)
      refute has_element?(view, row(schedule))
      assert has_element?(view, "#pipelines-schedules-empty")
    end

    test "New and Edit open the editor in the Workbench", ctx do
      set_feature_flag(:workbench_enabled, true)
      schedule = schedule!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-schedules-new") |> render_click()
      new_key = ScheduleItem.key(ctx.tenant.id, :new)
      assert_push_event(view, "workbench:open", %{item: ^new_key})

      view |> element("#pipelines-schedule-edit-#{schedule.id}") |> render_click()
      edit_key = ScheduleItem.key(ctx.tenant.id, schedule.id)
      assert_push_event(view, "workbench:open", %{item: ^edit_key})
    end

    test "a member who is not a tenant admin sees no write controls", ctx do
      schedule = schedule!(ctx)
      viewer = create_user()
      create_membership(viewer, ctx.tenant, "log_viewer")

      viewer =
        Ash.update!(viewer, %{current_tenant_id: ctx.tenant.id},
          action: :set_current_tenant,
          authorize?: false
        )

      {:ok, view, _html} = live(log_in_user(build_conn(), viewer), @tab_path)

      assert has_element?(view, row(schedule))
      refute has_element?(view, "#pipelines-schedules-new")
      refute has_element?(view, "#pipelines-schedule-menu-#{schedule.id}")
      assert has_element?(view, "#pipelines-schedule-enabled-#{schedule.id}[disabled]")
    end
  end

  describe "the editor" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)
      :ok
    end

    defp mount_workbench(conn, key) do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      render_hook(view, "open", %{"item" => key})
      view
    end

    defp change(view, params) do
      view
      |> form("#p0-schedule-form", %{"schedule_form" => params})
      |> render_change()
    end

    test "creates a schedule with an input and takes its key", ctx do
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, :new))

      assert has_element?(view, "#workbench-tab-0-select", "New schedule")
      assert has_element?(view, "#p0-schedule-inputs-none")

      change(view, %{"pipeline_name" => ctx.pipeline.name})
      assert has_element?(view, "#p0-schedule-input-queue")
      assert has_element?(view, "#p0-schedule-input-batch")

      view |> element("#p0-schedule-mode-continuous") |> render_click()
      assert has_element?(view, "#p0-schedule-placement")
      refute has_element?(view, "#p0-schedule-interval")

      change(view, %{
        "name" => "orders",
        "pipeline_name" => ctx.pipeline.name,
        "proxy_user_name" => ctx.proxy_user.username,
        "max_parallel" => "2",
        "inputs" => %{"queue" => "orders", "batch" => ""}
      })

      view |> element("#wb-schedule-save") |> render_click()

      [created] =
        Schedule |> Ash.Query.filter(name == "orders") |> Ash.read!(authorize?: false)

      assert created.tenant_id == ctx.tenant.id
      assert created.mode == :continuous
      assert created.max_parallel == 2
      assert created.inputs == %{"queue" => "orders"}
      refute created.enabled

      assert has_element?(view, "#workbench-tab-0-select", "orders")
    end

    test "the pipeline is picked by name, and a name that matches none says so", ctx do
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, :new))

      assert view |> element("#p0-schedule-pipeline") |> render() =~ ctx.pipeline.name

      change(view, %{"name" => "typo", "pipeline_name" => "no-such-pipeline"})
      refute render(view) =~ "No pipeline is named"
      assert has_element?(view, "#p0-schedule-inputs-none")

      view |> element("#wb-schedule-save") |> render_click()
      assert render(view) =~ "No pipeline is named no-such-pipeline."

      change(view, %{"pipeline_name" => ctx.pipeline.name})
      refute render(view) =~ "No pipeline is named"
      assert has_element?(view, "#p0-schedule-input-queue")
    end

    test "a required input left blank shows its message under the inputs", ctx do
      raise_module_level(ScheduleItem, :none)
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, :new))

      change(view, %{
        "name" => "no-queue",
        "pipeline_name" => ctx.pipeline.name,
        "proxy_user_name" => ctx.proxy_user.username
      })

      view |> element("#wb-schedule-save") |> render_click()

      assert has_element?(view, "#p0-schedule-inputs-error", "queue")
      assert [] = Schedule |> Ash.Query.filter(name == "no-queue") |> Ash.read!(authorize?: false)
    end

    test "edits a schedule", ctx do
      schedule = schedule!(ctx, %{name: "edit-me"})
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, schedule.id))

      assert has_element?(view, "#p0-schedule-interval")
      view |> element("#p0-schedule-mode-cron") |> render_click()

      change(view, %{"cron" => "0 6 * * *", "timezone" => "Europe/Stockholm", "timeout_s" => "30"})

      view |> element("#wb-schedule-save") |> render_click()

      updated = reload(schedule)
      assert updated.mode == :cron
      assert updated.cron == "0 6 * * *"
      assert updated.timezone == "Europe/Stockholm"
      assert updated.timeout_ms == 30_000
    end

    test "creates a consume schedule from the editor, and reopens it with every value", ctx do
      worker = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Order worker", private: true})
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, :new))

      refute has_element?(view, "#p0-schedule-source-section")
      view |> element("#p0-schedule-mode-consume") |> render_click()

      assert has_element?(view, "#p0-schedule-source-section")
      assert has_element?(view, "#p0-schedule-source option[value=memory_queue]", "Memory queue")
      refute has_element?(view, "#p0-schedule-source-settings")
      refute has_element?(view, "#p0-schedule-overlap")
      assert has_element?(view, "label[for=p0-schedule-max-parallel]", "Messages at once")
      assert has_element?(view, "label[for=p0-schedule-batch-size]", "Messages per poll")
      assert has_element?(view, "#p0-schedule-batch-size[value='']")
      assert has_element?(view, "label[for=p0-schedule-backoff-base]", "Poll pause base")
      assert has_element?(view, "label[for=p0-schedule-retry-base]", "Retry base")

      change(view, %{"source" => "memory_queue"})

      # The source's own fields, drawn from its schema.
      assert has_element?(view, "label[for=p0-schedule-source-setting-queue]", "queue")
      assert has_element?(view, "#p0-schedule-source-setting-queue-help", "in-memory queue")
      assert has_element?(view, "input#p0-schedule-source-setting-max_hold_ms[type=number]")

      change(view, %{
        "name" => "orders-in",
        "pipeline_name" => worker.name,
        "proxy_user_name" => ctx.proxy_user.username,
        "max_parallel" => "4",
        "batch_size" => "8",
        "source_settings" => %{"queue" => "orders", "max_hold_ms" => "180000"},
        "retry_base_ms" => "2000",
        "retry_max_ms" => "60000",
        "backoff_base_ms" => "1500"
      })

      view |> element("#wb-schedule-save") |> render_click()

      [created] =
        Schedule |> Ash.Query.filter(name == "orders-in") |> Ash.read!(authorize?: false)

      assert created.mode == :consume
      assert created.source == "memory_queue"
      assert created.source_settings == %{"queue" => "orders", "max_hold_ms" => 180_000}
      assert created.retry_base_ms == 2000
      assert created.retry_max_ms == 60_000
      assert created.backoff_base_ms == 1500
      assert created.max_parallel == 4
      assert created.batch_size == 8

      reopened = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, created.id))

      assert has_element?(reopened, "#p0-schedule-mode-consume[aria-checked=true]")
      assert has_element?(reopened, "#p0-schedule-source option[value=memory_queue][selected]")
      assert has_element?(reopened, "#p0-schedule-source-setting-queue[value=orders]")
      assert has_element?(reopened, "#p0-schedule-source-setting-max_hold_ms[value='180000']")
      assert has_element?(reopened, "#p0-schedule-batch-size[value='8']")
      assert has_element?(reopened, "#p0-schedule-retry-base[value='2000']")
      assert has_element?(reopened, "#p0-schedule-retry-max[value='60000']")
      refute has_element?(reopened, "#wb-schedule-unsaved")
    end

    test "a consume schedule's save keeps its source and settings", ctx do
      schedule =
        consumer!(ctx, %{
          name: "consume-me",
          placement: :spread,
          max_parallel: 3,
          source_settings: %{"queue" => "orders", "max_hold_ms" => 600_000},
          retry_base_ms: 7000
        })

      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, schedule.id))

      assert has_element?(view, "#p0-schedule-mode-consume[aria-checked=true]")
      refute has_element?(view, "#p0-schedule-interval")
      assert has_element?(view, "#p0-schedule-placement")
      assert has_element?(view, "label[for=p0-schedule-idle-delay]", "Wait after an empty poll")

      change(view, %{"name" => "consume-renamed"})
      view |> element("#wb-schedule-save") |> render_click()

      updated = reload(schedule)
      assert updated.name == "consume-renamed"
      assert updated.mode == :consume
      assert updated.source == "memory_queue"
      assert updated.source_settings == %{"queue" => "orders", "max_hold_ms" => 600_000}
      assert updated.placement == :spread
      assert updated.max_parallel == 3
      assert updated.retry_base_ms == 7000
      assert updated.retry_max_ms == schedule.retry_max_ms
    end

    test "Messages per poll whose hold does not fit says so under it; blank clears it", ctx do
      schedule =
        consumer!(ctx, %{
          name: "batched",
          batch_size: 2,
          source_settings: %{"queue" => "orders", "max_hold_ms" => 600_000}
        })

      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, schedule.id))
      assert has_element?(view, "#p0-schedule-batch-size[value='2']")
      # The settings explained with the fields, the hold worked out from them.
      assert has_element?(view, "#p0-schedule-consume-limits", "Messages per poll is how many")
      assert has_element?(view, "#p0-schedule-consume-limits", "Message retry decides")

      assert has_element?(
               view,
               "#p0-schedule-limits a[href='/docs/pipeline-schedules#polls-holds-and-pauses']"
             )

      assert has_element?(view, "#p0-schedule-hold", "2 min 30 s (1 min × 2 runs, and 30 s")

      # As typed: 10 at 4 at once is three runs; blank is one.
      change(view, %{"batch_size" => "10", "max_parallel" => "4", "timeout_s" => "90"})
      assert has_element?(view, "#p0-schedule-hold", "5 min (1 min 30 s × 3 runs, and 30 s")
      change(view, %{"batch_size" => "", "max_parallel" => "1", "timeout_s" => "60"})
      assert has_element?(view, "#p0-schedule-hold", "1 min 30 s (1 min × 1 run, and 30 s")
      change(view, %{"timeout_s" => "soon"})
      refute has_element?(view, "#p0-schedule-hold")
      change(view, %{"timeout_s" => "60"})

      # 10 at 1 at once: 10 runs of 60 s and 30 s to settle, past 600 000 ms.
      change(view, %{"batch_size" => "10"})
      view |> element("#wb-schedule-save") |> render_click()

      assert has_element?(view, "#p0-schedule-batch-size ~ p", "a hold of 630000 ms")
      assert reload(schedule).batch_size == 2

      change(view, %{"batch_size" => ""})
      view |> element("#wb-schedule-save") |> render_click()
      assert reload(schedule).batch_size == nil
    end

    test "records the source's calls as picked, and reopens with the pick", ctx do
      schedule = consumer!(ctx, %{name: "record-pick"})
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, schedule.id))

      assert has_element?(view, "#p0-schedule-record-source-calls-off[aria-checked=true]")
      # The cost in rows a day, named where it is picked.
      assert has_element?(view, "#p0-schedule-record-source-calls-help", "4,320 rows a day")

      view |> element("#p0-schedule-record-source-calls-messages") |> render_click()
      view |> element("#wb-schedule-save") |> render_click()
      assert reload(schedule).record_source_calls == :messages

      reopened = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, schedule.id))

      assert has_element?(
               reopened,
               "#p0-schedule-record-source-calls-messages[aria-checked=true]"
             )
    end

    test "a consumer switched to another mode saves without its source", ctx do
      schedule =
        consumer!(ctx, %{name: "was-consumer", batch_size: 2, record_source_calls: :all})

      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, schedule.id))

      view |> element("#p0-schedule-mode-continuous") |> render_click()
      refute has_element?(view, "#p0-schedule-source-section")
      refute has_element?(view, "#p0-schedule-batch-size")
      refute has_element?(view, "#p0-schedule-consume-limits")
      view |> element("#wb-schedule-save") |> render_click()

      updated = reload(schedule)
      assert updated.mode == :continuous
      assert updated.source == nil
      assert updated.source_settings == %{}
      assert updated.batch_size == nil
      assert updated.record_source_calls == :off
    end

    test "a consume schedule without a source, or with settings it refuses, says so", ctx do
      raise_module_level(ScheduleItem, :none)
      worker = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Order worker", private: true})
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, :new))

      view |> element("#p0-schedule-mode-consume") |> render_click()

      change(view, %{
        "name" => "no-source",
        "pipeline_name" => worker.name,
        "proxy_user_name" => ctx.proxy_user.username
      })

      view |> element("#wb-schedule-save") |> render_click()
      assert has_element?(view, "#p0-schedule-source ~ p", "needs a source")

      change(view, %{"source" => "memory_queue"})
      change(view, %{"source_settings" => %{"queue" => "orders", "max_hold_ms" => "soon"}})
      view |> element("#wb-schedule-save") |> render_click()

      assert has_element?(view, "#p0-schedule-source-settings-error", "Memory queue")

      assert [] =
               Schedule |> Ash.Query.filter(name == "no-source") |> Ash.read!(authorize?: false)
    end

    test "a source no plugin offers any more is kept, with a warning", ctx do
      schedule = consumer!(ctx, %{name: "orphan"})

      Repo.query!(
        "UPDATE pipeline_schedules SET source = 'gone_queue', source_settings = $2 WHERE id = $1",
        [Ecto.UUID.dump!(schedule.id), %{"queue" => "x"}]
      )

      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, schedule.id))

      assert has_element?(view, "#p0-schedule-source-missing", "gone_queue")
      assert has_element?(view, "#p0-schedule-source option[value=gone_queue][selected]")
      refute has_element?(view, "#p0-schedule-source-settings")
    end

    test "a new schedule's zone is the user's, picked from the settings' list", ctx do
      # Tokyo keeps no summer time, so the hour holds all year.
      set_timezone(ctx.user, "Asia/Tokyo")
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, :new))

      view |> element("#p0-schedule-mode-cron") |> render_click()

      assert has_element?(
               view,
               "select#p0-schedule-timezone option[value='Asia/Tokyo'][selected]"
             )

      assert has_element?(view, "select#p0-schedule-timezone option[value='US/Pacific']")

      change(view, %{"cron" => "0 6 * * *"})
      assert has_element?(view, "#p0-schedule-next-runs", "your time zone (Asia/Tokyo)")
      refute has_element?(view, "#p0-schedule-next-runs", "the cron reads its times in")

      change(view, %{"timezone" => "UTC"})
      assert has_element?(view, "#p0-schedule-next-runs", "the cron reads its times in UTC")
      assert has_element?(view, "#p0-schedule-next-runs li", "15:00:00")
    end

    test "a saved zone outside the list stays selected", ctx do
      schedule = schedule!(ctx, %{mode: :cron, cron: "0 6 * * *", timezone: "Etc/UTC"})
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, schedule.id))

      assert has_element?(view, "select#p0-schedule-timezone option[value='Etc/UTC'][selected]")

      # The user's UTC and the schedule's Etc/UTC are one clock: no note.
      assert has_element?(view, "#p0-schedule-next-runs", "your time zone (UTC)")
      refute has_element?(view, "#p0-schedule-next-runs", "the cron reads its times in")
    end

    test "a cron that never fires or does not parse says so", ctx do
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, :new))
      view |> element("#p0-schedule-mode-cron") |> render_click()
      refute has_element?(view, "#p0-schedule-next-runs")

      change(view, %{"cron" => "0 0 30 2 *"})
      assert has_element?(view, "#p0-schedule-next-runs", "This cron never fires.")

      change(view, %{"cron" => "not a cron"})
      assert has_element?(view, "#p0-schedule-next-runs", "No next runs:")
    end

    test "the preview is read again while the editor stays open", ctx do
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, :new))
      view |> element("#p0-schedule-mode-cron") |> render_click()
      change(view, %{"cron" => "* * * * * *"})
      before = view |> element("#p0-schedule-next-runs li:first-child") |> render()

      Process.sleep(1_100)

      Phoenix.LiveView.send_update(view.pid, ScheduleItem,
        id: "workbench-item:" <> ScheduleItem.key(ctx.tenant.id, :new),
        refresh_preview: true
      )

      refute view |> element("#p0-schedule-next-runs li:first-child") |> render() == before
    end

    test "a bad cron shows its message under the cron field", ctx do
      raise_module_level(ScheduleItem, :none)
      schedule = schedule!(ctx)
      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, schedule.id))

      view |> element("#p0-schedule-mode-cron") |> render_click()
      change(view, %{"cron" => "not a cron"})
      view |> element("#wb-schedule-save") |> render_click()

      assert has_element?(view, "#p0-schedule-cron.alternera-input-error")
      assert reload(schedule).mode == :interval
    end
  end

  describe "the flow's Schedules sheet" do
    test "lists the pipeline's schedules, opens each, and adds one for it", ctx do
      put_features(pipeline_schedules: true)
      schedule = schedule!(ctx, %{name: "orders-poll", enabled: true})

      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline.id}/flow")

      row = "#pipeline-flow-schedule-#{schedule.id}"
      assert has_element?(view, row, "orders-poll")
      assert has_element?(view, row, "every 60 s")
      refute has_element?(view, "#pipeline-flow-schedule-next-#{schedule.id}")

      assert has_element?(
               view,
               ~s|#{row}[data-workbench-open="#{ScheduleItem.key(ctx.tenant.id, schedule.id)}"]|
             )

      add_key = ScheduleItem.key(ctx.tenant.id, {:new, ctx.pipeline.id})

      assert has_element?(
               view,
               ~s|#pipeline-flow-schedules-add[data-workbench-open="#{add_key}"]|
             )

      # A schedule saved elsewhere shows up (`Schedules.changed/1`).
      other = schedule!(ctx, %{name: "nightly"})
      Schedules.changed(ctx.tenant.id)
      assert has_element?(view, "#pipeline-flow-schedule-#{other.id}", "nightly")
    end

    test "an enabled cron schedule shows its next run in the user's time zone", ctx do
      put_features(pipeline_schedules: true)
      set_timezone(ctx.user, "Asia/Tokyo")

      schedule =
        schedule!(ctx, %{mode: :cron, cron: "0 6 * * *", timezone: "Etc/UTC", enabled: true})

      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline.id}/flow")

      assert has_element?(view, "#pipeline-flow-schedule-next-#{schedule.id}", "15:00:00")
    end

    test "is not drawn where schedules are unlicensed and the pipeline has none", ctx do
      put_features(pipeline_schedules: false)
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline.id}/flow")
      refute has_element?(view, "#pipeline-flow-schedules")
    end

    test "Add schedule opens a new schedule with the pipeline picked", ctx do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)

      view = mount_workbench(ctx.conn, ScheduleItem.key(ctx.tenant.id, {:new, ctx.pipeline.id}))

      assert view |> element("#p0-schedule-pipeline") |> render() =~
               ~s(value="#{ctx.pipeline.name}")

      assert has_element?(view, "#p0-schedule-input-queue")
      refute has_element?(view, "#wb-schedule-unsaved")
    end
  end
end
