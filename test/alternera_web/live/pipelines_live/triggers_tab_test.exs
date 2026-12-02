defmodule AlterneraWeb.PipelinesLive.TriggersTabTest do
  @moduledoc """
  The Triggers tab of the Pipelines page (`/pipelines?pipelines_tab=triggers`,
  `PipelinesLive.TriggersTab`) and the trigger editor in the Workbench
  (`Workbench.TriggerItem`): the list with its state, the on/off switch and
  a refused enable, Run now while triggers are switched off, delete, New and Edit
  opening the editor, and creating and editing a trigger there; and the
  flow's Triggers sheet (`PipelinesLive.FlowTriggers`).
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias Alternera.Licensing
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.Pipelines.TriggerState
  alias Alternera.Repo
  alias Alternera.Testing.Environment
  alias AlterneraWeb.PipelinesLive.TriggersTab
  alias AlterneraWeb.Workbench.TriggerItem
  alias AlterneraWeb.WorkbenchLive

  @tab_path "/pipelines?pipelines_tab=triggers"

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

  defp trigger!(ctx, attrs \\ %{}) do
    Trigger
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

  # A source trigger over the test-only source `"memory_queue"`
  # (`config/test.exs`), on a pipeline that declares no parameters.
  defp consumer!(ctx, attrs) do
    pipeline =
      insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Order worker", private: true})

    trigger!(
      ctx,
      Map.merge(
        %{
          pipeline_id: pipeline.id,
          mode: :source,
          interval_ms: nil,
          inputs: %{},
          source: "memory_queue",
          source_settings: %{"queue" => "orders"}
        },
        attrs
      )
    )
  end

  defp reload(trigger), do: Ash.get!(Trigger, trigger.id, authorize?: false)

  @body_step %{
    "id" => "append",
    "plugin" => "transform",
    "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
  }

  # The tenant's Allow body transformations switched off, and a pipeline
  # with a body step, which then fails with body_unavailable.
  defp body_reader!(ctx) do
    off =
      ctx.tenant
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: false},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(off.id, off)

    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "Body reader",
      private: true,
      before: [@body_step]
    })
  end

  defp set_timezone(user, zone) do
    Ash.update!(user, %{timezone: zone}, action: :update_preferences, authorize?: false)
  end

  defp row(trigger), do: "[data-row-id='#{trigger.id}'] > .main-row-content"

  defp environment!(ctx, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name}, tenant: ctx.tenant.id)
    |> Ash.create!(authorize?: false)
  end

  describe "the tab" do
    test "is a tab of the Pipelines page, with its help link and an empty state", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#pipelines-triggers-tab a[data-help-topic=pipeline_triggers]")
      assert has_element?(view, "#pipelines-triggers-empty")
      assert has_element?(view, "#pipelines-triggers-empty-new-schedule", "New schedule")
      assert has_element?(view, "#pipelines-triggers-empty-new-source", "New source trigger")
      refute has_element?(view, "#pipelines-filter-form")
    end

    test "lists a trigger with its pipeline, timing, last run and counters", ctx do
      trigger = trigger!(ctx, %{name: "orders-consumer"})

      Ash.Seed.seed!(TriggerState, %{
        trigger_id: trigger.id,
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

      assert has_element?(view, "#{row(trigger)} [data-col-id=name]", "orders-consumer")
      assert has_element?(view, "#{row(trigger)} [data-col-id=pipeline]", "Queue consumer")

      assert has_element?(
               view,
               "#pipelines-trigger-pipeline-#{trigger.id}[href='/pipelines/#{trigger.pipeline_id}/flow']",
               "Queue consumer"
             )

      assert has_element?(view, "#{row(trigger)} [data-col-id=timing]", "every 60 s")

      assert has_element?(
               view,
               "#{row(trigger)} [data-col-id=last-run] [data-outcome=failed]",
               "Failed"
             )

      assert has_element?(view, "#{row(trigger)} [data-col-id=done]", "2")
      assert has_element?(view, "#{row(trigger)} [data-col-id=skipped]", "3")
      assert has_element?(view, "#{row(trigger)} [data-col-id=node]", "node-a@host")

      refute has_element?(view, "#pipelines-trigger-details-#{trigger.id}")
      view |> element(row(trigger)) |> render_click()

      assert has_element?(view, "#pipelines-trigger-run-#{trigger.id}-0", "queue unreachable")
      assert has_element?(view, "#pipelines-trigger-run-#{trigger.id}-1 [data-workbench-open]")
      assert has_element?(view, "#pipelines-trigger-details-#{trigger.id} th", "(UTC)")
    end

    # Deleting a pipeline deletes its triggers, so a name is missing when
    # the user cannot read the pipeline: another tenant's, seeded past the
    # checks.
    test "a trigger whose pipeline the user cannot read shows its id, unlinked", ctx do
      elsewhere = insert_pipeline(%{tenant_id: create_tenant().id, name: "Elsewhere"})

      trigger =
        Ash.Seed.seed!(Trigger, %{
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
               "span#pipelines-trigger-pipeline-#{trigger.id}",
               trigger.pipeline_id
             )

      refute has_element?(view, "#{row(trigger)} [data-col-id=pipeline] a")
    end

    test "lists a source trigger with its source and message counters", ctx do
      trigger = consumer!(ctx, %{name: "orders-in", max_parallel: 4, placement: :spread})
      error_at = ~U[2026-11-14 10:00:00Z]

      Ash.Seed.seed!(TriggerState, %{
        trigger_id: trigger.id,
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

      assert has_element?(view, "#{row(trigger)} [data-col-id=timing]", "Source")

      assert has_element?(
               view,
               "#{row(trigger)} [data-col-id=timing]",
               "Memory queue, 4 messages at once, spread"
             )

      assert has_element?(
               view,
               "#pipelines-trigger-messages-#{trigger.id}",
               "7 deliveries, 5 acked, 1 retried, 1 rejected, 2 not settled"
             )

      # The column truncates the line; its title keeps all of it.
      assert has_element?(
               view,
               "#pipelines-trigger-messages-#{trigger.id}[title='7 deliveries, 5 acked, 1 retried, 1 rejected, 2 not settled']"
             )

      refute has_element?(view, "#pipelines-trigger-run-#{trigger.id}")

      view |> element(row(trigger)) |> render_click()

      assert has_element?(view, "#pipelines-trigger-consumer-#{trigger.id}", "Received")
      assert has_element?(view, "#pipelines-trigger-received-#{trigger.id}", "7 deliveries")

      assert has_element?(
               view,
               "#pipelines-trigger-received-#{trigger.id}[title*='not distinct messages']"
             )

      assert has_element?(view, "#pipelines-trigger-consumer-#{trigger.id}", "Not settled")
      # Polling, told apart from stopped with recording off.
      assert has_element?(view, "#pipelines-trigger-polls-#{trigger.id}", "12")
      assert has_element?(view, "#pipelines-trigger-polls-#{trigger.id}", "(9 empty)")
      assert has_element?(view, "#pipelines-trigger-last-poll-#{trigger.id}", "2026-11-14")

      assert has_element?(
               view,
               "span#pipelines-trigger-source-calls-#{trigger.id}",
               "Not recorded"
             )

      assert has_element?(
               view,
               "#pipelines-trigger-consumer-error-#{trigger.id}",
               "the queue refused the receive"
             )
    end

    test "a source trigger's timing names its source, slots and placement" do
      trigger = %Trigger{
        mode: :source,
        source: "memory_queue",
        max_parallel: 1,
        placement: :one_node
      }

      assert TriggersTab.mode_label(:source) == "Source"
      assert TriggersTab.timing(trigger) == "Memory queue, 1 message at once, one instance"

      assert TriggersTab.timing(%{trigger | source: "no-such-plugin"}) ==
               "no-such-plugin, 1 message at once, one instance"

      # Messages per poll, when set.
      assert TriggersTab.timing(%{trigger | batch_size: 10}) ==
               "Memory queue, 10 per poll, 1 message at once, one instance"
    end

    test "a consumer that never polled says so; recorded source calls link to the Monitor",
         ctx do
      trigger = consumer!(ctx, %{name: "recorded-in", record_source_calls: :all})

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      view |> element(row(trigger)) |> render_click()

      assert has_element?(view, "#pipelines-trigger-last-poll-#{trigger.id}", "Never")

      assert has_element?(
               view,
               "a#pipelines-trigger-source-calls-#{trigger.id}[href*='trace_id=#{trigger.id}']",
               "Every call"
             )

      assert TriggersTab.source_calls_path(trigger) =~ "monitor_tab=http"
    end

    test "the pipeline opens in the Workbench", ctx do
      trigger = trigger!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(
               view,
               "#pipelines-trigger-pipeline-#{trigger.id}[data-workbench-open='pipeline-flow:#{ctx.pipeline.id}']"
             )
    end

    test "a cron trigger's next run is in the user's time zone", ctx do
      # Tokyo keeps no summer time, so the hour holds all year.
      set_timezone(ctx.user, "Asia/Tokyo")

      trigger =
        trigger!(ctx, %{mode: :cron, cron: "0 6 * * *", timezone: "Etc/UTC", enabled: true})

      off = trigger!(ctx, %{mode: :cron, cron: "0 6 * * *", timezone: "Etc/UTC"})

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#{row(trigger)} [data-col-id=timing]", "0 6 * * *")
      # The cron's zone on a line of its own, where the cell does not cut it.
      assert has_element?(view, "#pipelines-trigger-zone-#{trigger.id}", "in Etc/UTC")
      assert has_element?(view, "#pipelines-trigger-next-#{trigger.id}", "15:00:00")
      assert has_element?(view, "#pipelines-trigger-next-#{trigger.id}", "(JST)")

      # The time headings name the user's zone, as the other tables' do.
      assert has_element?(
               view,
               ".alternera-table-head [data-col-id=last-run]",
               "(JST)"
             )

      {:ok, now, 0} = DateTime.from_iso8601("2026-11-13T10:00:00Z")

      refute has_element?(view, "#pipelines-trigger-next-#{off.id}")

      assert {:ok, [at]} = TriggersTab.next_runs(trigger, 1, now)
      assert DateTime.to_iso8601(at) == "2026-11-14T06:00:00Z"
      assert {:ok, []} = TriggersTab.next_runs(off, 1, now)
      assert {:ok, []} = TriggersTab.next_runs(trigger!(ctx, %{enabled: true}), 1, now)
    end

    test "switches a trigger on", ctx do
      trigger = trigger!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-trigger-enabled-#{trigger.id}") |> render_click()

      assert reload(trigger).enabled
      assert has_element?(view, "#pipelines-trigger-enabled-#{trigger.id}[aria-checked=true]")
    end

    test "a refused enable shows its message", ctx do
      # Past the tenant's max_trigger_runs (20 by default).
      trigger = trigger!(ctx, %{max_parallel: 50})
      raise_module_level(AlterneraWeb.PipelinesLive.TriggersTab, :none)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-trigger-enabled-#{trigger.id}") |> render_click()

      refute reload(trigger).enabled
      assert has_element?(view, "#pipelines-triggers-error")
      assert has_element?(view, "#pipelines-trigger-enabled-#{trigger.id}[aria-checked=false]")
    end

    test "a consumer whose body steps cannot run is marked, a schedule is not", ctx do
      pipeline = body_reader!(ctx)
      consumer = consumer!(ctx, %{pipeline_id: pipeline.id, name: "reads"})
      schedule = trigger!(ctx, %{pipeline_id: pipeline.id, name: "ticks"})
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#pipelines-trigger-body-#{consumer.id}", "Body steps fail")
      refute has_element?(view, "#pipelines-trigger-body-#{schedule.id}")
    end

    # The suite switches triggers off (`:pipeline_triggers_enabled`).
    test "Run now where triggers are switched off says why", ctx do
      trigger = trigger!(ctx, %{enabled: true})
      raise_module_level(AlterneraWeb.PipelinesLive.TriggersTab, :none)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-trigger-run-#{trigger.id}") |> render_click()
      assert has_element?(view, "#pipelines-triggers-error-text", "switched off")
    end

    test "the expanded row runs and edits the trigger as its menu does", ctx do
      set_feature_flag(:workbench_enabled, true)
      trigger = trigger!(ctx, %{enabled: true})
      raise_module_level(AlterneraWeb.PipelinesLive.TriggersTab, :none)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element(row(trigger)) |> render_click()

      view |> element("#pipelines-trigger-details-run-#{trigger.id}") |> render_click()
      assert has_element?(view, "#pipelines-triggers-error-text", "switched off")

      view |> element("#pipelines-trigger-details-edit-#{trigger.id}") |> render_click()
      edit_key = TriggerItem.key(ctx.tenant.id, trigger.id)
      assert_push_event(view, "workbench:open", %{item: ^edit_key})
    end

    test "deletes a trigger", ctx do
      trigger = trigger!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-trigger-delete-#{trigger.id}") |> render_click()

      assert [] = Trigger |> Ash.Query.filter(id == ^trigger.id) |> Ash.read!(authorize?: false)
      refute has_element?(view, row(trigger))
      assert has_element?(view, "#pipelines-triggers-empty")
    end

    test "New and Edit open the editor in the Workbench", ctx do
      set_feature_flag(:workbench_enabled, true)
      trigger = trigger!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      # New offers the two kinds, as the Tests page offers a mock or a spy.
      view |> element("#pipelines-triggers-new-schedule") |> render_click()
      schedule_key = TriggerItem.key(ctx.tenant.id, {:new, :schedule})
      assert_push_event(view, "workbench:open", %{item: ^schedule_key})

      view |> element("#pipelines-triggers-new-source") |> render_click()
      source_key = TriggerItem.key(ctx.tenant.id, {:new, :source})
      assert_push_event(view, "workbench:open", %{item: ^source_key})

      view |> element("#pipelines-trigger-edit-#{trigger.id}") |> render_click()
      edit_key = TriggerItem.key(ctx.tenant.id, trigger.id)
      assert_push_event(view, "workbench:open", %{item: ^edit_key})
    end

    test "a member who is not a tenant admin sees no write controls", ctx do
      trigger = trigger!(ctx)
      viewer = create_user()
      create_membership(viewer, ctx.tenant, "log_viewer")

      viewer =
        Ash.update!(viewer, %{current_tenant_id: ctx.tenant.id},
          action: :set_current_tenant,
          authorize?: false
        )

      {:ok, view, _html} = live(log_in_user(build_conn(), viewer), @tab_path)

      assert has_element?(view, row(trigger))
      refute has_element?(view, "#pipelines-triggers-new")
      refute has_element?(view, "#pipelines-trigger-menu-#{trigger.id}")
      assert has_element?(view, "#pipelines-trigger-enabled-#{trigger.id}[disabled]")

      view |> element(row(trigger)) |> render_click()
      assert has_element?(view, "#pipelines-trigger-details-#{trigger.id}")
      refute has_element?(view, "#pipelines-trigger-details-run-#{trigger.id}")
      refute has_element?(view, "#pipelines-trigger-details-edit-#{trigger.id}")
    end
  end

  describe "the tab in an environment" do
    test "shows the picked environment's state and says where a trigger runs", ctx do
      put_features(environments: true)
      qa = environment!(ctx, "QA")
      trigger = trigger!(ctx, %{environment_ids: [qa.id]})
      at = DateTime.utc_now()

      pending =
        State.empty()
        |> State.add_started()
        |> State.add_run(%{
          outcome: :failed,
          at: at,
          duration_ms: 1,
          error: "only in QA",
          exchange_id: nil
        })

      :ok =
        State.flush(
          {trigger.id, qa.id},
          ctx.tenant.id,
          pending,
          1,
          0
        )

      {:ok, view, _html} = live(ctx.conn, @tab_path <> "&environment=#{qa.id}")
      note = view |> element("#pipelines-trigger-places-#{trigger.id}") |> render()
      assert note =~ "Runs in Live, QA"
      assert note =~ "shown: QA"
      assert has_element?(view, "#{row(trigger)} [data-col-id=last-run] [data-outcome=failed]")

      {:ok, live_view, _html} = live(ctx.conn, @tab_path <> "&environment=none")
      refute has_element?(live_view, "#{row(trigger)} [data-col-id=last-run] [data-outcome]")
    end

    test "says a trigger does not run in the picked environment", ctx do
      put_features(environments: true)
      qa = environment!(ctx, "QA")
      trigger = trigger!(ctx)

      {:ok, view, _html} = live(ctx.conn, @tab_path <> "&environment=#{qa.id}")

      assert view |> element("#pipelines-trigger-places-#{trigger.id}") |> render() =~
               "Not run in QA"
    end

    test "names no places without the environments licence", ctx do
      put_features(environments: false)
      trigger = trigger!(ctx)
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      refute has_element?(view, "#pipelines-trigger-places-#{trigger.id}")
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
      |> form("#p0-trigger-form", %{"trigger_form" => params})
      |> render_change()
    end

    test "warns that a consumer's pipeline cannot run its body steps", ctx do
      pipeline = body_reader!(ctx)
      trigger = consumer!(ctx, %{pipeline_id: pipeline.id, name: "reads"})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      assert has_element?(view, "#p0-trigger-pipeline-body", "body_unavailable")

      # Another pipeline, without body steps, has no warning.
      change(view, %{"pipeline_name" => ctx.pipeline.name})
      refute has_element?(view, "#p0-trigger-pipeline-body")
    end

    # A switch on the Triggers tab, or an agent's save, reaches an open
    # editor of the trigger (`{:triggers_changed, tenant_id}`); a switch
    # changed in the editor itself is kept.
    test "the Enabled switch follows the trigger switched elsewhere", ctx do
      trigger = trigger!(ctx)
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))
      refute has_element?(view, "#p0-trigger-enabled[checked]")

      {:ok, on} = Ash.update(trigger, %{enabled: true}, authorize?: false)
      assert has_element?(view, "#p0-trigger-enabled[checked]")

      change(view, %{"enabled" => "false"})
      {:ok, _on_again} = Ash.update(on, %{description: "touched"}, authorize?: false)
      refute has_element?(view, "#p0-trigger-enabled[checked]")
    end

    test "creates a trigger with an input and takes its key", ctx do
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, {:new, :schedule}))

      assert has_element?(view, "#workbench-tab-0-select", "New schedule")
      assert has_element?(view, "#p0-trigger-inputs-none")

      change(view, %{"pipeline_name" => ctx.pipeline.name})
      assert has_element?(view, "#p0-trigger-input-queue")
      assert has_element?(view, "#p0-trigger-input-batch")

      view |> element("#p0-trigger-mode-continuous") |> render_click()
      assert has_element?(view, "#p0-trigger-placement")
      refute has_element?(view, "#p0-trigger-interval")

      change(view, %{
        "name" => "orders",
        "pipeline_name" => ctx.pipeline.name,
        "proxy_user_name" => ctx.proxy_user.username,
        "max_parallel" => "2",
        "inputs" => %{"queue" => "orders", "batch" => ""}
      })

      view |> element("#wb-trigger-save") |> render_click()

      [created] =
        Trigger |> Ash.Query.filter(name == "orders") |> Ash.read!(authorize?: false)

      assert created.tenant_id == ctx.tenant.id
      assert created.mode == :continuous
      assert created.max_parallel == 2
      assert created.inputs == %{"queue" => "orders"}
      refute created.enabled

      assert has_element?(view, "#workbench-tab-0-select", "orders")
    end

    test "the pipeline is picked by name, and a name that matches none says so", ctx do
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, {:new, :schedule}))

      assert view |> element("#p0-trigger-pipeline") |> render() =~ ctx.pipeline.name

      change(view, %{"name" => "typo", "pipeline_name" => "no-such-pipeline"})
      refute render(view) =~ "No pipeline is named"
      assert has_element?(view, "#p0-trigger-inputs-none")

      view |> element("#wb-trigger-save") |> render_click()
      assert render(view) =~ "No pipeline is named no-such-pipeline."

      change(view, %{"pipeline_name" => ctx.pipeline.name})
      refute render(view) =~ "No pipeline is named"
      assert has_element?(view, "#p0-trigger-input-queue")
    end

    test "a pipeline the proxy does not serve is picked with a warning", ctx do
      off = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Switched off", enabled: false})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, {:new, :schedule}))

      change(view, %{"pipeline_name" => ctx.pipeline.name})
      refute has_element?(view, "#p0-trigger-pipeline-unserved")

      change(view, %{"pipeline_name" => off.name})
      assert has_element?(view, "#p0-trigger-pipeline-unserved", "does not serve this pipeline")

      change(view, %{"pipeline_name" => ctx.pipeline.name})
      refute has_element?(view, "#p0-trigger-pipeline-unserved")
    end

    test "the warning goes when the picked pipeline is enabled while the form is open", ctx do
      off = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Switched off", enabled: false})
      key = TriggerItem.key(ctx.tenant.id, {:new, :schedule})
      view = mount_workbench(ctx.conn, key)

      change(view, %{"pipeline_name" => off.name})
      assert has_element?(view, "#p0-trigger-pipeline-unserved")

      {:ok, _on} = Ash.update(off, %{enabled: true}, authorize?: false)

      Phoenix.LiveView.send_update(view.pid, TriggerItem,
        id: "workbench-item:" <> key,
        refresh_preview: true
      )

      refute has_element?(view, "#p0-trigger-pipeline-unserved")
    end

    test "a required input left blank shows its message under the inputs", ctx do
      raise_module_level(TriggerItem, :none)
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, {:new, :schedule}))

      change(view, %{
        "name" => "no-queue",
        "pipeline_name" => ctx.pipeline.name,
        "proxy_user_name" => ctx.proxy_user.username
      })

      view |> element("#wb-trigger-save") |> render_click()

      assert has_element?(view, "#p0-trigger-inputs-error", "queue")
      assert [] = Trigger |> Ash.Query.filter(name == "no-queue") |> Ash.read!(authorize?: false)
    end

    test "edits a trigger", ctx do
      trigger = trigger!(ctx, %{name: "edit-me"})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      assert has_element?(view, "#p0-trigger-interval")
      view |> element("#p0-trigger-mode-cron") |> render_click()

      change(view, %{"cron" => "0 6 * * *", "timezone" => "Europe/Stockholm", "timeout_s" => "30"})

      view |> element("#wb-trigger-save") |> render_click()

      updated = reload(trigger)
      assert updated.mode == :cron
      assert updated.cron == "0 6 * * *"
      assert updated.timezone == "Europe/Stockholm"
      assert updated.timeout_ms == 30_000
    end

    test "Runs in picks the environments, with the licence only", ctx do
      put_features(environments: true)
      qa = environment!(ctx, "QA")
      trigger = trigger!(ctx, %{name: "places"})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      assert has_element?(view, "#p0-trigger-runs-in-live[checked]")
      refute has_element?(view, "#p0-trigger-runs-in-#{qa.id}[checked]")

      change(view, %{"runs_in_live" => "false", "environment_ids" => ["", qa.id]})
      view |> element("#wb-trigger-save") |> render_click()

      updated = reload(trigger)
      refute updated.runs_in_live
      assert updated.environment_ids == [qa.id]
    end

    test "Runs in in another order than the boxes' is no change", ctx do
      put_features(environments: true)
      qa = environment!(ctx, "QA")
      dev = environment!(ctx, "Dev")
      # A pipeline without inputs: a blank optional input posted is a change
      # of its own.
      plain = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Plain", private: true})

      trigger =
        trigger!(ctx, %{
          pipeline_id: plain.id,
          inputs: %{},
          environment_ids: Enum.sort([qa.id, dev.id], :desc)
        })

      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      change(view, %{"runs_in_live" => "true", "environment_ids" => ["", qa.id, dev.id]})
      refute has_element?(view, "#wb-trigger-discard:not([disabled])")
      change(view, %{"runs_in_live" => "true", "environment_ids" => ["", dev.id, qa.id]})
      refute has_element?(view, "#wb-trigger-discard:not([disabled])")
    end

    test "Runs in is not drawn without the environments licence", ctx do
      put_features(environments: false)
      environment!(ctx, "QA")
      trigger = trigger!(ctx)
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))
      assert has_element?(view, "#p0-trigger-form")
      refute has_element?(view, "#p0-trigger-runs-in")
    end

    test "creates a source trigger from the editor, and reopens it with every value", ctx do
      worker = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Order worker", private: true})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, {:new, :source}))

      # A source trigger has no mode to pick.
      refute has_element?(view, "#p0-trigger-mode")
      assert has_element?(view, "#p0-trigger-timing h3", "Polling")
      assert has_element?(view, "#p0-trigger-source-section")
      assert has_element?(view, "#p0-trigger-source option[value=memory_queue]", "Memory queue")
      refute has_element?(view, "#p0-trigger-source-settings")
      refute has_element?(view, "#p0-trigger-overlap")
      assert has_element?(view, "label[for=p0-trigger-max-parallel]", "Messages at once")
      assert has_element?(view, "label[for=p0-trigger-batch-size]", "Messages per poll")
      assert has_element?(view, "#p0-trigger-batch-size[value='']")
      assert has_element?(view, "label[for=p0-trigger-backoff-base]", "Poll pause base")
      assert has_element?(view, "label[for=p0-trigger-retry-base]", "Retry base")

      change(view, %{"source" => "memory_queue"})

      # The source's own fields, drawn from its schema.
      assert has_element?(view, "label[for=p0-trigger-source-setting-queue]", "queue")
      assert has_element?(view, "#p0-trigger-source-setting-queue-help", "in-memory queue")
      assert has_element?(view, "input#p0-trigger-source-setting-max_hold_ms[type=number]")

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

      view |> element("#wb-trigger-save") |> render_click()

      [created] =
        Trigger |> Ash.Query.filter(name == "orders-in") |> Ash.read!(authorize?: false)

      assert created.mode == :source
      assert created.source == "memory_queue"
      assert created.source_settings == %{"queue" => "orders", "max_hold_ms" => 180_000}
      assert created.retry_base_ms == 2000
      assert created.retry_max_ms == 60_000
      assert created.backoff_base_ms == 1500
      assert created.max_parallel == 4
      assert created.batch_size == 8

      reopened = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, created.id))

      refute has_element?(reopened, "#p0-trigger-mode")
      assert has_element?(reopened, "#p0-trigger-source option[value=memory_queue][selected]")
      assert has_element?(reopened, "#p0-trigger-source-setting-queue[value=orders]")
      assert has_element?(reopened, "#p0-trigger-source-setting-max_hold_ms[value='180000']")
      assert has_element?(reopened, "#p0-trigger-batch-size[value='8']")
      assert has_element?(reopened, "#p0-trigger-retry-base[value='2000']")
      assert has_element?(reopened, "#p0-trigger-retry-max[value='60000']")
      refute has_element?(reopened, "#wb-trigger-discard:not([disabled])")
    end

    test "a source trigger's save keeps its source and settings", ctx do
      trigger =
        consumer!(ctx, %{
          name: "consume-me",
          placement: :spread,
          max_parallel: 3,
          source_settings: %{"queue" => "orders", "max_hold_ms" => 600_000},
          retry_base_ms: 7000
        })

      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      refute has_element?(view, "#p0-trigger-mode")
      refute has_element?(view, "#p0-trigger-interval")
      assert has_element?(view, "#p0-trigger-placement")
      assert has_element?(view, "label[for=p0-trigger-idle-delay]", "Wait after an empty poll")

      change(view, %{"name" => "consume-renamed"})
      view |> element("#wb-trigger-save") |> render_click()

      updated = reload(trigger)
      assert updated.name == "consume-renamed"
      assert updated.mode == :source
      assert updated.source == "memory_queue"
      assert updated.source_settings == %{"queue" => "orders", "max_hold_ms" => 600_000}
      assert updated.placement == :spread
      assert updated.max_parallel == 3
      assert updated.retry_base_ms == 7000
      assert updated.retry_max_ms == trigger.retry_max_ms
    end

    test "Messages per poll whose hold does not fit says so under it; blank clears it", ctx do
      trigger =
        consumer!(ctx, %{
          name: "batched",
          batch_size: 2,
          source_settings: %{"queue" => "orders", "max_hold_ms" => 600_000}
        })

      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))
      assert has_element?(view, "#p0-trigger-batch-size[value='2']")
      # The settings explained with the fields, the hold worked out from them.
      assert has_element?(view, "#p0-trigger-message-limits", "Messages per poll is how many")
      assert has_element?(view, "#p0-trigger-message-limits", "Message retry decides")

      assert has_element?(
               view,
               "#p0-trigger-limits a[href='/docs/pipeline-triggers#polls-holds-and-pauses']"
             )

      assert has_element?(view, "#p0-trigger-hold", "2 min 30 s (1 min × 2 runs, and 30 s")

      # As typed: 10 at 4 at once is three runs; blank is one.
      change(view, %{"batch_size" => "10", "max_parallel" => "4", "timeout_s" => "90"})
      assert has_element?(view, "#p0-trigger-hold", "5 min (1 min 30 s × 3 runs, and 30 s")
      change(view, %{"batch_size" => "", "max_parallel" => "1", "timeout_s" => "60"})
      assert has_element?(view, "#p0-trigger-hold", "1 min 30 s (1 min × 1 run, and 30 s")
      change(view, %{"timeout_s" => "soon"})
      refute has_element?(view, "#p0-trigger-hold")
      change(view, %{"timeout_s" => "60"})

      # 10 at 1 at once: 10 runs of 60 s and 30 s to settle, past 600 000 ms.
      change(view, %{"batch_size" => "10"})
      view |> element("#wb-trigger-save") |> render_click()

      assert has_element?(view, "#p0-trigger-batch-size ~ p", "a hold of 630000 ms")
      assert reload(trigger).batch_size == 2

      change(view, %{"batch_size" => ""})
      view |> element("#wb-trigger-save") |> render_click()
      assert reload(trigger).batch_size == nil
    end

    test "records the source's calls as picked, and reopens with the pick", ctx do
      trigger = consumer!(ctx, %{name: "record-pick"})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      assert has_element?(view, "#p0-trigger-record-source-calls-off[aria-checked=true]")
      # The cost in rows a day, named where it is picked.
      assert has_element?(view, "#p0-trigger-record-source-calls-help", "4,320 rows a day")

      view |> element("#p0-trigger-record-source-calls-messages") |> render_click()
      view |> element("#wb-trigger-save") |> render_click()
      assert reload(trigger).record_source_calls == :messages

      reopened = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      assert has_element?(
               reopened,
               "#p0-trigger-record-source-calls-messages[aria-checked=true]"
             )
    end

    test "a trigger keeps its kind: a schedule offers no source, a source trigger no mode",
         ctx do
      consumer = consumer!(ctx, %{name: "a-consumer"})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, consumer.id))

      refute has_element?(view, "#p0-trigger-mode")
      assert has_element?(view, "#p0-trigger-source-section")
      assert TriggerItem.heading(%{trigger: consumer, kind: :source}) == "Source · a-consumer"

      schedule = trigger!(ctx, %{name: "a-schedule"})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, schedule.id))

      assert has_element?(view, "#p0-trigger-mode-continuous")
      refute has_element?(view, "#p0-trigger-mode-source")
      refute has_element?(view, "#p0-trigger-source-section")
      refute has_element?(view, "#p0-trigger-poll-wait")
    end

    test "a source trigger's long poll wait saves in seconds, and blank clears it", ctx do
      trigger = consumer!(ctx, %{name: "waits"})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      assert has_element?(view, "#p0-trigger-poll-wait[value='']")
      change(view, %{"poll_wait_s" => "1"})
      view |> element("#wb-trigger-save") |> render_click()
      assert reload(trigger).poll_wait_ms == 1_000

      reopened = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))
      assert has_element?(reopened, "#p0-trigger-poll-wait[value='1']")

      # The memory queue waits at most a second: a longer wait is refused.
      change(reopened, %{"poll_wait_s" => "5"})
      reopened |> element("#wb-trigger-save") |> render_click()
      assert has_element?(reopened, "#p0-trigger-poll-wait ~ p", "waits at most 1000 ms")
      assert reload(trigger).poll_wait_ms == 1_000

      # The limit is named in seconds, as the field is typed.
      change(reopened, %{"poll_wait_s" => "90"})
      reopened |> element("#wb-trigger-save") |> render_click()
      assert has_element?(reopened, "#p0-trigger-poll-wait ~ p", "less than or equal to 60")
      refute has_element?(reopened, "#p0-trigger-poll-wait ~ p", "60000")
      assert reload(trigger).poll_wait_ms == 1_000

      change(reopened, %{"poll_wait_s" => "1", "timeout_s" => "5000"})
      reopened |> element("#wb-trigger-save") |> render_click()
      assert has_element?(reopened, "#p0-trigger-timeout ~ p", "less than or equal to 900")
      refute has_element?(reopened, "#p0-trigger-timeout ~ p", "900000")
      change(reopened, %{"timeout_s" => "60"})

      change(reopened, %{"poll_wait_s" => ""})
      reopened |> element("#wb-trigger-save") |> render_click()
      assert reload(trigger).poll_wait_ms == nil
    end

    test "a source trigger without a source, or with settings it refuses, says so", ctx do
      raise_module_level(TriggerItem, :none)
      worker = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Order worker", private: true})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, {:new, :source}))

      change(view, %{
        "name" => "no-source",
        "pipeline_name" => worker.name,
        "proxy_user_name" => ctx.proxy_user.username
      })

      view |> element("#wb-trigger-save") |> render_click()
      assert has_element?(view, "#p0-trigger-source ~ p", "needs a source")

      change(view, %{"source" => "memory_queue"})
      change(view, %{"source_settings" => %{"queue" => "orders", "max_hold_ms" => "soon"}})
      view |> element("#wb-trigger-save") |> render_click()

      assert has_element?(view, "#p0-trigger-source-settings-error", "Memory queue")

      assert [] =
               Trigger |> Ash.Query.filter(name == "no-source") |> Ash.read!(authorize?: false)
    end

    test "a source no plugin offers any more is kept, with a warning", ctx do
      trigger = consumer!(ctx, %{name: "orphan"})

      Repo.query!(
        "UPDATE pipeline_triggers SET source = 'gone_queue', source_settings = $2 WHERE id = $1",
        [Ecto.UUID.dump!(trigger.id), %{"queue" => "x"}]
      )

      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      assert has_element?(view, "#p0-trigger-source-missing", "gone_queue")
      assert has_element?(view, "#p0-trigger-source option[value=gone_queue][selected]")
      refute has_element?(view, "#p0-trigger-source-settings")
    end

    test "a new trigger's zone is the user's, picked from the settings' list", ctx do
      # Tokyo keeps no summer time, so the hour holds all year.
      set_timezone(ctx.user, "Asia/Tokyo")
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, {:new, :schedule}))

      view |> element("#p0-trigger-mode-cron") |> render_click()

      assert has_element?(
               view,
               "select#p0-trigger-timezone option[value='Asia/Tokyo'][selected]"
             )

      assert has_element?(view, "select#p0-trigger-timezone option[value='US/Pacific']")

      change(view, %{"cron" => "0 6 * * *"})
      assert has_element?(view, "#p0-trigger-next-runs", "your time zone (Asia/Tokyo)")
      refute has_element?(view, "#p0-trigger-next-runs", "the cron reads its times in")

      change(view, %{"timezone" => "UTC"})
      assert has_element?(view, "#p0-trigger-next-runs", "the cron reads its times in UTC")
      assert has_element?(view, "#p0-trigger-next-runs li", "15:00:00")
    end

    test "a saved zone outside the list stays selected", ctx do
      trigger = trigger!(ctx, %{mode: :cron, cron: "0 6 * * *", timezone: "Etc/UTC"})
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      assert has_element?(view, "select#p0-trigger-timezone option[value='Etc/UTC'][selected]")

      # The user's UTC and the trigger's Etc/UTC are one clock: no note.
      assert has_element?(view, "#p0-trigger-next-runs", "your time zone (UTC)")
      refute has_element?(view, "#p0-trigger-next-runs", "the cron reads its times in")
    end

    test "a cron that never fires or does not parse says so", ctx do
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, {:new, :schedule}))
      view |> element("#p0-trigger-mode-cron") |> render_click()
      refute has_element?(view, "#p0-trigger-next-runs")

      change(view, %{"cron" => "0 0 30 2 *"})
      assert has_element?(view, "#p0-trigger-next-runs", "This cron never fires.")

      change(view, %{"cron" => "not a cron"})
      assert has_element?(view, "#p0-trigger-next-runs", "No next runs:")
    end

    test "the preview is read again while the editor stays open", ctx do
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, {:new, :schedule}))
      view |> element("#p0-trigger-mode-cron") |> render_click()
      change(view, %{"cron" => "* * * * * *"})
      before = view |> element("#p0-trigger-next-runs li:first-child") |> render()

      Process.sleep(1_100)

      Phoenix.LiveView.send_update(view.pid, TriggerItem,
        id: "workbench-item:" <> TriggerItem.key(ctx.tenant.id, {:new, :schedule}),
        refresh_preview: true
      )

      refute view |> element("#p0-trigger-next-runs li:first-child") |> render() == before
    end

    test "a bad cron shows its message under the cron field", ctx do
      raise_module_level(TriggerItem, :none)
      trigger = trigger!(ctx)
      view = mount_workbench(ctx.conn, TriggerItem.key(ctx.tenant.id, trigger.id))

      view |> element("#p0-trigger-mode-cron") |> render_click()
      change(view, %{"cron" => "not a cron"})
      view |> element("#wb-trigger-save") |> render_click()

      assert has_element?(view, "#p0-trigger-cron.alternera-input-error")
      assert reload(trigger).mode == :interval
    end
  end

  describe "the Pipeline panel's Triggers box" do
    test "lists the pipeline's triggers, opens each, and adds one for it", ctx do
      trigger = trigger!(ctx, %{name: "orders-poll", enabled: true})

      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline.id}/flow")
      refute has_element?(view, "#pipeline-flow-triggers")
      open_pipeline_panel(view)

      row = "#pipeline-flow-trigger-#{trigger.id}"
      assert has_element?(view, row, "orders-poll")
      assert has_element?(view, row, "every 60 s")
      refute has_element?(view, "#pipeline-flow-trigger-next-#{trigger.id}")

      assert has_element?(
               view,
               ~s|#{row}[data-workbench-open="#{TriggerItem.key(ctx.tenant.id, trigger.id)}"]|
             )

      for kind <- [:schedule, :source] do
        add_key = TriggerItem.key(ctx.tenant.id, {:new, kind, ctx.pipeline.id})

        assert has_element?(
                 view,
                 ~s|#pipeline-flow-triggers-add-#{kind}[data-workbench-open="#{add_key}"]|
               )
      end

      # A trigger saved elsewhere shows up (`Triggers.changed/1`).
      other = trigger!(ctx, %{name: "nightly"})
      Triggers.changed(ctx.tenant.id)
      assert has_element?(view, "#pipeline-flow-trigger-#{other.id}", "nightly")
    end

    test "an enabled cron trigger shows its next run in the user's time zone", ctx do
      set_timezone(ctx.user, "Asia/Tokyo")

      trigger =
        trigger!(ctx, %{mode: :cron, cron: "0 6 * * *", timezone: "Etc/UTC", enabled: true})

      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline.id}/flow")
      open_pipeline_panel(view)

      assert has_element?(view, "#pipeline-flow-trigger-next-#{trigger.id}", "15:00:00")
    end

    test "lists every row in full, with no Show more", ctx do
      trigger = trigger!(ctx, %{name: "nightly"})
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline.id}/flow")
      open_pipeline_panel(view)

      assert has_element?(view, "#pipeline-flow-triggers #pipeline-flow-trigger-#{trigger.id}")
      refute has_element?(view, "#pipeline-flow-triggers [phx-hook='FlowBoxClamp']")
    end

    test "Parallel: a section at the end of the Details column", ctx do
      trigger = trigger!(ctx, %{name: "nightly"})

      {:ok, view, _html} =
        live(ctx.conn, ~p"/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

      section = "#pipeline-editor-column-details #pipeline-editor-triggers"
      assert has_element?(view, "#{section} #pipeline-editor-trigger-#{trigger.id}", "nightly")
      assert has_element?(view, "#{section} #pipeline-editor-triggers-add-schedule")
    end

    test "Schedule opens a new schedule with the pipeline picked", ctx do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)

      view =
        mount_workbench(
          ctx.conn,
          TriggerItem.key(ctx.tenant.id, {:new, :schedule, ctx.pipeline.id})
        )

      assert view |> element("#p0-trigger-pipeline") |> render() =~
               ~s(value="#{ctx.pipeline.name}")

      assert has_element?(view, "#p0-trigger-input-queue")
      refute has_element?(view, "#wb-trigger-discard:not([disabled])")
    end
  end

  # The box sits in the Pipeline panel, which the Pipeline card opens.
  defp open_pipeline_panel(view) do
    render_hook(view, "select_node", %{"path" => "pipeline"})
  end
end
