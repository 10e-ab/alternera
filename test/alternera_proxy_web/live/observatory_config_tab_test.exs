defmodule AlterneraProxyWeb.ObservatoryConfigTabTest do
  @moduledoc """
  Basic mount tests for the Observatory `config` tab (027): runner status
  card, targets section, schedules section, and the target/schedule modals.

  Also covers the 027 option-B admin gating: the config tab and non-local
  target selection are admin-only, and target/schedule mutation events are
  refused server-side for non-admins.

  The observatory feature flag is scoped to the test process (and the LiveView
  it spawns) via `Licensing.put_test_override/2` rather than the global
  application env, so this can stay async.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  use Oban.Testing, repo: AlterneraProxy.ObanRepo

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Observatory.PullWorker
  alias AlterneraProxy.Observatory.Schedule
  alias AlterneraProxy.Observatory.Target
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Observatory.TestWorker

  setup %{conn: conn} do
    features = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.put(features, :observatory_enabled, true)
    )

    tenant = create_tenant(%{name: "Obs Tenant #{System.unique_integer([:positive])}"})

    admin =
      create_user(%{
        email: "obs_admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        is_super_admin: true
      })

    non_admin =
      create_user(%{
        email: "obs_user_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, admin), non_admin_conn: log_in_user(build_conn(), non_admin)}
  end

  test "mounts the config tab with runner status, targets, and schedules sections", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    assert has_element?(view, "#runner-status-card")
    assert has_element?(view, "#observatory-targets")
    assert has_element?(view, "#observatory-schedules")
    assert has_element?(view, "#new-target-button")
    assert has_element?(view, "#new-schedule-button")

    # Run history surfaces are hidden on the config tab
    refute has_element?(view, "#observatory-filters")
    refute has_element?(view, "#observatory-runs")
  end

  test "opens the target creation modal", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    view |> element("#new-target-button") |> render_click()

    assert has_element?(view, "#target-form")
    assert has_element?(view, "#target-form-submit")
  end

  test "the target form round-trips the second system tenant and its own key", %{conn: conn} do
    # The isolation tests need a SECOND tenant, and an API key carries one
    # tenant_id — so the operator configures a second scoped key here rather
    # than the harness holding one privileged key spanning both tenants.
    tenant_2 = Ash.UUID.generate()
    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    view |> element("#new-target-button") |> render_click()

    view
    |> form("#target-form", %{
      "target" => %{
        "name" => "two-tenant-target",
        "proxy_host" => "203.0.113.9",
        "proxy_port" => "8888",
        "phoenix_scheme" => "http",
        "phoenix_host" => "127.0.0.1",
        "phoenix_port" => "4000",
        "system_tenant_id" => Ash.UUID.generate(),
        "system_tenant_2_id" => tenant_2,
        "system_api_key" => "sys-key",
        "system_api_key_2" => "sys-key-2",
        "test_auth_mode" => "auto",
        "enabled" => "true"
      }
    })
    |> render_submit()

    target =
      Target
      |> Ash.Query.filter(name == "two-tenant-target")
      |> Ash.read_one!(authorize?: false)

    assert target.system_tenant_2_id == tenant_2
    assert {:ok, "sys-key-2"} = Target.get_decrypted_system_api_key_2(target)
    # Still its own key, not a copy of the first tenant's.
    assert {:ok, "sys-key"} = Target.get_decrypted_system_api_key(target)

    # The typed secret must never come back in the rendered HTML.
    refute render(view) =~ "sys-key-2"
  end

  test "opens the schedule creation modal", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    view |> element("#new-schedule-button") |> render_click()

    assert has_element?(view, "#schedule-form")
    assert has_element?(view, "#schedule-form-submit")
  end

  test "non-admin requesting ?tab=config lands on the default tab without a Configuration tab button",
       %{non_admin_conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    # Fell back to the default tab: run history is visible, config tab is not
    assert has_element?(view, "#observatory-runs")
    refute has_element?(view, "#runner-status-card")
    refute has_element?(view, "#observatory-targets")
    refute has_element?(view, "#observatory-schedules")

    # The Configuration tab button is not rendered at all
    refute has_element?(view, "#observatory-tabs button[phx-value-tab=config]")
  end

  test "non-admin does not see the target dropdown in the load trigger selector", %{
    conn: admin_conn,
    non_admin_conn: conn
  } do
    {:ok, view, _html} = live(conn, "/observatory")

    view |> element("button[phx-click=toggle_load_selector]") |> render_click()
    refute has_element?(view, "#load-target-picker")

    # Admins keep the target picker
    {:ok, admin_view, _html} = live(admin_conn, "/observatory")

    admin_view |> element("button[phx-click=toggle_load_selector]") |> render_click()
    assert has_element?(admin_view, "#load-target-picker")
  end

  test "admin can select a non-local target via the picker", %{conn: conn} do
    _local = create_target!(%{name: "Local", is_local: true})
    remote = create_target!(%{name: "Remote EU", is_local: false})

    {:ok, view, _html} = live(conn, "/observatory")

    view |> element("button[phx-click=toggle_load_selector]") |> render_click()

    view
    |> element("#load-target-picker button[phx-value-target_id='#{remote.id}']")
    |> render_click()

    assert :sys.get_state(view.pid).socket.assigns.selected_load_target_id == remote.id
  end

  describe "load trigger presets (spec 047)" do
    test "the preset picker lists None plus the four presets and summarises the chosen one", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/observatory")
      view |> element("button[phx-click=toggle_load_selector]") |> render_click()

      assert has_element?(
               view,
               "#load-preset-picker button[phx-value-preset='']",
               "None (custom)"
             )

      for name <- ~w(pipeline-smoke pipeline-full-forward pipeline-full-reverse pipeline-large) do
        assert has_element?(view, "#load-preset-picker button[phx-value-preset='#{name}']")
      end

      refute has_element?(view, "#load-preset-summary")

      view
      |> element("#load-preset-picker button[phx-value-preset='pipeline-large']")
      |> render_click()

      assert has_element?(view, "#load-preset-summary", "transform:stream")
      assert has_element?(view, "#load-preset-summary", "interpreted")
      # The protocol picker is optional with a preset: the run button stays live.
      refute has_element?(view, "#trigger-load-button[disabled]")

      view |> element("#load-preset-picker button[phx-value-preset='']") |> render_click()
      refute has_element?(view, "#load-preset-summary")
    end

    @tag :use_oban_repo
    test "a preset with no protocol enqueues a run carrying only the preset and changed knobs",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/observatory")
      manual_oban!(view)

      view |> element("button[phx-click=toggle_load_selector]") |> render_click()

      view
      |> element("#load-preset-picker button[phx-value-preset='pipeline-smoke']")
      |> render_click()

      # Choosing a preset leaves no protocol ticked.
      assert MapSet.size(:sys.get_state(view.pid).socket.assigns.selected_load_protocols) == 0

      view |> element("#trigger-load-button") |> render_click()

      assert [job] = all_enqueued(worker: PullWorker)
      assert job.args["preset"] == "pipeline-smoke"
      assert job.args["test_type"] == "load"
      refute Map.has_key?(job.args, "protocols")
      refute Map.has_key?(job.args, "payloads")
      refute Map.has_key?(job.args, "methods")
    end

    @tag :use_oban_repo
    test "without a preset the run carries every knob as before", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/observatory")
      manual_oban!(view)

      view |> element("button[phx-click=toggle_load_selector]") |> render_click()
      view |> element("#trigger-load-button") |> render_click()

      assert [job] = all_enqueued(worker: PullWorker)
      refute Map.has_key?(job.args, "preset")
      assert job.args["protocols"] != []
      assert job.args["payloads"] == ["small"]
      assert job.args["methods"] == ["get"]
    end
  end

  describe "load trigger pipeline axes (spec 047)" do
    @tag :use_oban_repo
    test "ticked profile, door and mode ride on the enqueued run", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/observatory")
      manual_oban!(view)
      open_load_selector(view)
      only_protocols(view, ~w(http2))

      for id <- ~w(load-profile-transform-full load-door-reverse load-mode-compiled) do
        view |> element("##{id}") |> render_click()
      end

      assert has_element?(view, "#trigger-load-button", "Run 1 Test")
      view |> element("#trigger-load-button") |> render_click()

      assert [job] = all_enqueued(worker: PullWorker)
      assert job.args["protocols"] == ["http2"]
      assert job.args["pipeline_profiles"] == ["transform:full"]
      assert job.args["doors"] == ["reverse"]
      assert job.args["modes"] == ["compiled"]

      assert [axis] = TestWorker.pipeline_axes(job.args)
      assert TestWorker.run_label("http2", axis) == "pl-transform_full-reverse-compiled-http2"
    end

    @tag :use_oban_repo
    test "a profile alone takes the default doors and modes", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/observatory")
      manual_oban!(view)
      open_load_selector(view)
      only_protocols(view, ~w(http))

      view |> element("#load-profile-script-stream") |> render_click()
      view |> element("#trigger-load-button") |> render_click()

      assert [job] = all_enqueued(worker: PullWorker)
      assert job.args["pipeline_profiles"] == ["script:stream"]
      assert job.args["doors"] == ["forward"]
      assert job.args["modes"] == ["interpreted"]
    end

    @tag :use_oban_repo
    test "no profile ticked is a plain run without axes keys", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/observatory")
      manual_oban!(view)
      open_load_selector(view)

      view |> element("#trigger-load-button") |> render_click()

      assert [job] = all_enqueued(worker: PullWorker)

      for key <- ~w(doors pipeline_profiles modes) do
        refute Map.has_key?(job.args, key)
      end
    end

    @tag :use_oban_repo
    test "doors or modes without a profile are refused", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/observatory")
      manual_oban!(view)
      open_load_selector(view)

      view |> element("#load-door-reverse") |> render_click()
      view |> element("#load-mode-compiled") |> render_click()
      view |> element("#trigger-load-button") |> render_click()

      assert flash_error(view) == "Select at least one pipeline profile to run doors or modes"
      assert all_enqueued(worker: PullWorker) == []
    end

    @tag :use_oban_repo
    test "choosing a preset hides and drops the axes", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/observatory")
      manual_oban!(view)
      open_load_selector(view)

      view |> element("#load-profile-transform-full") |> render_click()
      view |> element("#load-door-reverse") |> render_click()
      assert has_element?(view, "#load-pipeline-axes")

      view
      |> element("#load-preset-picker button[phx-value-preset='pipeline-smoke']")
      |> render_click()

      refute has_element?(view, "#load-pipeline-axes")

      # Back to custom: the boxes return, unticked.
      view |> element("#load-preset-picker button[phx-value-preset='']") |> render_click()
      assert has_element?(view, "#load-pipeline-axes")
      refute has_element?(view, "#load-profile-transform-full[checked]")

      view |> element("#load-profile-transform-full") |> render_click()

      view
      |> element("#load-preset-picker button[phx-value-preset='pipeline-smoke']")
      |> render_click()

      view |> element("#trigger-load-button") |> render_click()

      assert [job] = all_enqueued(worker: PullWorker)
      assert job.args["preset"] == "pipeline-smoke"

      for key <- ~w(doors pipeline_profiles modes) do
        refute Map.has_key?(job.args, key)
      end
    end

    test "the run count multiplies in the axes and skips protocols the reverse door refuses",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/observatory")
      open_load_selector(view)
      only_protocols(view, ~w(http2))

      view |> element("#load-profile-transform-full") |> render_click()
      view |> element("#load-door-reverse") |> render_click()
      # Interpreted by default, both when both are ticked.
      assert has_element?(view, "#trigger-load-button", "Run 1 Test")
      view |> element("#load-mode-interpreted") |> render_click()
      view |> element("#load-mode-compiled") |> render_click()
      assert has_element?(view, "#trigger-load-button", "Run 2 Tests")

      # Every protocol on the reverse door: only the ones it takes count.
      view |> element("button[phx-click=select_all_load_protocols]") |> render_click()
      reverse = length(AlterneraProxy.Observatory.reverse_door_protocols())
      assert has_element?(view, "#trigger-load-button", "Run #{reverse * 2} Tests")

      # Adding the forward door adds every protocol, and a second payload doubles it.
      view |> element("#load-door-forward") |> render_click()
      all = length(AlterneraProxy.Observatory.protocols())
      assert has_element?(view, "#trigger-load-button", "Run #{(reverse + all) * 2} Tests")

      view
      |> element("input[phx-click=toggle_load_payload][phx-value-payload=medium]")
      |> render_click()

      assert has_element?(view, "#trigger-load-button", "Run #{(reverse + all) * 4} Tests")

      # Profile "none" runs one mode only.
      view |> element("#load-profile-transform-full") |> render_click()
      view |> element("#load-profile-none") |> render_click()
      assert has_element?(view, "#trigger-load-button", "Run #{(reverse + all) * 2} Tests")
    end
  end

  defp open_load_selector(view) do
    view |> element("button[phx-click=toggle_load_selector]") |> render_click()
  end

  defp only_protocols(view, protocols) do
    view |> element("button[phx-click=deselect_all_load_protocols]") |> render_click()

    for protocol <- protocols do
      view
      |> element("input[phx-click=toggle_load_protocol][phx-value-protocol=#{protocol}]")
      |> render_click()
    end
  end

  describe "load schedule presets and pipeline axes (spec 047)" do
    setup do
      %{
        target:
          create_target!(%{name: "Local #{System.unique_integer([:positive])}", is_local: true})
      }
    end

    test "a preset schedule stores the preset and no protocols, and edits back", %{
      conn: conn,
      target: target
    } do
      {:ok, view, _html} = live(conn, "/observatory?tab=config")
      view |> element("#new-schedule-button") |> render_click()

      refute has_element?(view, "#schedule-preset-summary")
      assert has_element?(view, "#schedule-pipeline-axes")

      # Choosing a preset clears the protocol boxes and hides the custom axes.
      render_change(view, "validate_schedule", %{
        "schedule" => %{
          "test_type" => "load",
          "preset" => "pipeline-smoke",
          "protocols" => ["http", "http2"],
          "payloads" => ["small"],
          "methods" => ["get"]
        }
      })

      assert has_element?(view, "#schedule-preset-summary", "transform:full")
      refute has_element?(view, "#schedule-form input[name='schedule[protocols][]'][checked]")
      refute has_element?(view, "#schedule-pipeline-axes")

      view
      |> element("#schedule-form")
      |> render_submit(%{
        "schedule" => %{
          "name" => "Nightly smoke",
          "cron_schedule" => "0 3 * * *",
          "target_id" => target.id,
          "warmup" => "2",
          "enabled" => "true"
        }
      })

      refute has_element?(view, "#schedule-form")
      schedule = schedule_named!("Nightly smoke")

      assert schedule.options == %{
               "preset" => "pipeline-smoke",
               "warmup" => "2",
               "multiplier" => "1"
             }

      assert has_element?(view, "#schedule-options-#{schedule.id}", "pipeline-smoke")

      view |> element("#edit-schedule-#{schedule.id}") |> render_click()
      assert has_element?(view, "#schedule_preset option[value=pipeline-smoke][selected]")
      assert has_element?(view, "#schedule-preset-summary")

      # A type switch away and back keeps the preset.
      render_change(view, "validate_schedule", %{"schedule" => %{"test_type" => "system"}})
      render_change(view, "validate_schedule", %{"schedule" => %{"test_type" => "load"}})
      assert has_element?(view, "#schedule_preset option[value=pipeline-smoke][selected]")
    end

    test "a preset schedule keeps the knobs moved off their defaults", %{
      conn: conn,
      target: target
    } do
      {:ok, view, _html} = live(conn, "/observatory?tab=config")
      view |> element("#new-schedule-button") |> render_click()

      render_submit(view, "save_schedule", %{
        "schedule" => %{
          "name" => "Large h2",
          "cron_schedule" => "0 4 * * *",
          "test_type" => "load",
          "target_id" => target.id,
          "preset" => "pipeline-large",
          "protocols" => ["http2"],
          "payloads" => ["small", "medium"],
          "methods" => ["get"],
          "warmup" => "1",
          "multiplier" => "3",
          "enabled" => "true"
        }
      })

      assert schedule_named!("Large h2").options == %{
               "preset" => "pipeline-large",
               "protocols" => ["http2"],
               "payloads" => ["small", "medium"],
               "warmup" => "1",
               "multiplier" => "3"
             }
    end

    test "custom axes are stored in vocabulary order with defaults, and edit back", %{
      conn: conn,
      target: target
    } do
      {:ok, view, _html} = live(conn, "/observatory?tab=config")
      view |> element("#new-schedule-button") |> render_click()

      view
      |> element("#schedule-form")
      |> render_submit(%{
        "schedule" => %{
          "name" => "Axes",
          "cron_schedule" => "0 5 * * *",
          "target_id" => target.id,
          "protocols" => ["http"],
          "pipeline_profiles" => ["transform:full", "headers"],
          "doors" => ["reverse", "forward"],
          "enabled" => "true"
        }
      })

      schedule = schedule_named!("Axes")
      assert schedule.options["pipeline_profiles"] == ["headers", "transform:full"]
      assert schedule.options["doors"] == ["forward", "reverse"]
      assert schedule.options["modes"] == ["interpreted"]
      assert schedule.options["protocols"] == ["http"]
      refute Map.has_key?(schedule.options, "preset")

      assert has_element?(
               view,
               "#schedule-options-#{schedule.id}",
               "headers, transform:full · forward, reverse · interpreted"
             )

      view |> element("#edit-schedule-#{schedule.id}") |> render_click()
      assert has_element?(view, "#schedule_pipeline_profiles input[value=headers][checked]")

      assert has_element?(
               view,
               "#schedule_pipeline_profiles input[value='transform:full'][checked]"
             )

      refute has_element?(view, "#schedule_pipeline_profiles input[value=script][checked]")
      assert has_element?(view, "#schedule_doors input[value=reverse][checked]")
      assert has_element?(view, "#schedule_modes input[value=interpreted][checked]")
      refute has_element?(view, "#schedule_modes input[value=compiled][checked]")

      render_change(view, "validate_schedule", %{"schedule" => %{"test_type" => "conformance"}})
      render_change(view, "validate_schedule", %{"schedule" => %{"test_type" => "load"}})
      assert has_element?(view, "#schedule_pipeline_profiles input[value=headers][checked]")
    end

    test "a plain load schedule stores no axes keys", %{conn: conn, target: target} do
      {:ok, view, _html} = live(conn, "/observatory?tab=config")
      view |> element("#new-schedule-button") |> render_click()

      view
      |> element("#schedule-form")
      |> render_submit(%{
        "schedule" => %{
          "name" => "Plain",
          "cron_schedule" => "0 6 * * *",
          "target_id" => target.id,
          "enabled" => "true"
        }
      })

      schedule = schedule_named!("Plain")

      for key <- ~w(preset doors pipeline_profiles modes) do
        refute Map.has_key?(schedule.options, key)
      end

      assert schedule.options["protocols"] != []
      refute has_element?(view, "#schedule-options-#{schedule.id}")
    end

    test "unknown axis values, doors without a profile and an unknown preset are refused", %{
      conn: conn,
      target: target
    } do
      {:ok, view, _html} = live(conn, "/observatory?tab=config")
      view |> element("#new-schedule-button") |> render_click()

      base = %{
        "name" => "Refused",
        "cron_schedule" => "0 7 * * *",
        "test_type" => "load",
        "target_id" => target.id,
        "protocols" => ["http"],
        "payloads" => ["small"],
        "methods" => ["get"],
        "enabled" => "true"
      }

      for {extra, message} <- [
            {%{"pipeline_profiles" => ["nope"]}, "Unknown pipeline profile"},
            {%{"doors" => ["reverse"]}, "Select at least one pipeline profile"},
            {%{"preset" => "pipeline-nope"}, "Unknown preset"},
            {%{"protocols" => []}, "Select at least one protocol, or a preset"}
          ] do
        render_submit(view, "save_schedule", %{"schedule" => Map.merge(base, extra)})
        assert flash_error(view) =~ message
        assert has_element?(view, "#schedule-form")
      end

      assert [] =
               Schedule |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.name == "Refused"))
    end
  end

  test "target mutation events are refused server-side for non-admins", %{non_admin_conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory")

    targets_before = Target |> Ash.read!(authorize?: false) |> length()

    # Open-modal event is refused with a flash and no modal. Flash messages
    # are not rendered into the page HTML in this app (flash_group is an
    # empty container), so assert the flash on the LiveView socket directly.
    render_click(view, "new_target", %{})
    assert flash_error(view) == "Administrator access required"

    # notify_error also pushes a visible toast notification
    assert_push_event(view, "notification", %{
      type: "error",
      message: "Administrator access required"
    })

    refute has_element?(view, "#target-form")

    # Direct submit is refused and creates nothing
    render_submit(view, "save_target", %{
      "target" => %{
        "name" => "Forged Target",
        "proxy_host" => "example.com",
        "proxy_port" => "8888",
        "phoenix_scheme" => "http",
        "phoenix_host" => "example.com",
        "phoenix_port" => "4000",
        "enabled" => "true"
      }
    })

    assert flash_error(view) == "Administrator access required"
    assert Target |> Ash.read!(authorize?: false) |> length() == targets_before
    refute Target |> Ash.read!(authorize?: false) |> Enum.any?(&(&1.name == "Forged Target"))
  end

  test "target column shows snapshot names and the target filter narrows the run list", %{
    conn: conn
  } do
    alpha = create_run!("Target Alpha")
    beta = create_run!("Target Beta")

    {:ok, view, _html} = live(conn, "/observatory")

    # Both runs visible; the Target column renders the snapshot name
    assert has_element?(view, "#run-#{alpha.id}")
    assert has_element?(view, "#run-#{beta.id}")
    assert has_element?(view, "#run-#{alpha.id}", "Target Alpha")
    assert has_element?(view, "#run-#{beta.id}", "Target Beta")

    # Setting the target filter narrows the list to matching snapshot names
    view
    |> element("#observatory-filters")
    |> render_change(%{"filters" => %{"target" => "Target Alpha"}})

    assert has_element?(view, "#run-#{alpha.id}")
    refute has_element?(view, "#run-#{beta.id}")

    # "(no target)" matches only runs without a snapshot (none here)
    view
    |> element("#observatory-filters")
    |> render_change(%{"filters" => %{"target" => "__none__"}})

    refute has_element?(view, "#run-#{alpha.id}")
    refute has_element?(view, "#run-#{beta.id}")
  end

  defp create_run!(target_name) do
    TestRun
    |> Ash.Changeset.for_create(
      :create,
      %{
        type: :load,
        trigger: "manual",
        protocol: "http",
        payload: "small",
        config: %{"target_snapshot" => %{"name" => target_name}}
      },
      actor: AlterneraProxy.SystemActor.new()
    )
    |> Ash.create!()
  end

  # Oban picks its engine from the inserting process AND its `$callers`,
  # and any one of them left on the configured `:inline` mode makes the job
  # run in-process (the whole PullWorker -> TestWorker chain). The insert
  # runs in the LiveView process, whose `$callers` include this test
  # process, so both are set to manual; `:sys.replace_state/2` runs the fun
  # inside the LiveView process. The test process's flag dies with it.
  defp manual_oban!(view) do
    Process.put(:oban_testing, :manual)

    :sys.replace_state(view.pid, fn state ->
      Process.put(:oban_testing, :manual)
      state
    end)
  end

  defp schedule_named!(name) do
    assert [schedule] =
             Schedule |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.name == name))

    schedule
  end

  defp flash_error(view) do
    view.pid
    |> :sys.get_state()
    |> then(& &1.socket.assigns.flash)
    |> Phoenix.Flash.get(:error)
  end

  defp create_target!(attrs) do
    defaults = %{
      proxy_host: "127.0.0.1",
      proxy_port: 8888,
      phoenix_scheme: :http,
      phoenix_host: "127.0.0.1",
      phoenix_port: 4000,
      enabled: true
    }

    Target
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), authorize?: false)
    |> Ash.create!()
  end
end
