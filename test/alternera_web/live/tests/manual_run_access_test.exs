defmodule AlterneraWeb.Tests.ManualRunAccessTest do
  @moduledoc """
  Running a probe or a scenario by hand sends the saved request with the
  bearer token of a matching auth profile, so it spends that profile's
  credentials. It needs the tenant admin or test admin role, the one that
  creates tests (`AlterneraWeb.TestWriteAccess`). A `log_viewer` gets no
  Run control on the Tests page, and a `run_probe` or `run_scenario` event
  pushed by hand is refused by all three handlers: the page, the tests list
  and the scenarios tab. A test admin and a tenant admin get the control and
  the run starts.

  Nothing here leaves the machine. The probe's target names a variable that
  does not exist, so an accepted run stops at "Missing variable" and records
  that as its execution; the scenario has no steps.
  """

  use AlterneraWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.RefusalLogHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.MaskingFixtures
  alias Alternera.Testing.{Scenario, ScenarioExecution, Test, TestExecution}

  @notify_timeout 5_000
  @probes_denied "You don't have permission to run probes"
  @scenarios_denied "You don't have permission to run scenarios"
  @missing_variable "Missing variable: {{MANUAL_RUN_UNSET_HOST}}"

  @list "#tests-list-tab-probes"
  @scenarios "#scenarios-tab"

  setup do
    # The test env runs at `level: :none`. A module-scoped level lets the
    # refusals through without unmuting anything else.
    raise_module_level(AlterneraWeb.TestWriteAccess, :warning)

    # Both features are off by default.
    set_feature_flag(:probes_enabled, true)
    set_feature_flag(:scenarios_enabled, true)

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    probe =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Manual run probe #{System.unique_integer([:positive])}",
          type: :probe,
          enabled: true,
          status_code: 200,
          target_url: "http://{{MANUAL_RUN_UNSET_HOST}}/health",
          timeout_ms: 1_000,
          conditions: %{}
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    scenario =
      Scenario
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Manual run scenario #{System.unique_integer([:positive])}",
          steps: []
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, probe: probe, scenario: scenario}
  end

  defp sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  # The probes table with the probe's row expanded: the row's Actions menu,
  # and the Run Probe item in it, render only for an expanded row.
  defp probes_path(probe),
    do: "/tests?tests_tab=probes&tests_view=table&tests_row_expanded=#{probe.id}"

  defp scenarios_path, do: "/tests?tests_tab=scenarios"

  defp run_probe_button(probe), do: "#test-details-run-probe-#{probe.id}"
  defp run_scenario_button(scenario), do: "#run-scenario-#{scenario.id}"

  # Executions live in partitioned tables that refuse an unbounded read.
  defp since, do: DateTime.add(DateTime.utc_now(), -300, :second)

  defp probe_executions(probe) do
    since = since()

    TestExecution
    |> Ash.Query.filter(test_id == ^probe.id and inserted_at >= ^since)
    |> Ash.read!(authorize?: false, tenant: probe.tenant_id)
  end

  defp scenario_executions(scenario) do
    since = since()

    ScenarioExecution
    |> Ash.Query.filter(scenario_id == ^scenario.id and inserted_at >= ^since)
    |> Ash.read!(authorize?: false, tenant: scenario.tenant_id)
  end

  defp assert_refused(view, message) do
    assert_push_event(view, "notification", %{type: "error", message: msg}, @notify_timeout)
    assert msg == message
  end

  defp assert_started(view, message) do
    assert_push_event(view, "notification", %{type: "info", message: ^message}, @notify_timeout)
  end

  defp refute_started(view, message) do
    refute_push_event(view, "notification", %{message: ^message})
  end

  # The run is a Task of the page; wait for the execution it records so the
  # Task is not still writing when the test's database owner exits.
  defp await_probe_execution(probe) do
    assert_eventually(fn ->
      assert [%{failure_reason: @missing_variable}] = probe_executions(probe)
    end)
  end

  defp await_scenario_execution(scenario) do
    assert_eventually(fn ->
      assert [%{execution_result: result}] = scenario_executions(scenario)
      assert result != :running
    end)
  end

  describe "a log_viewer" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "log_viewer")}
    end

    test "gets no Run Probe control in the row's menu", %{conn: conn, probe: probe} do
      {:ok, view, _html} = live(conn, probes_path(probe))

      # Reading is untouched: the row is there and expanded, with its menu.
      assert has_element?(view, "#actions_dropdown_#{probe.id}")

      refute has_element?(view, run_probe_button(probe))
      refute has_element?(view, "[phx-click='run_probe']")
    end

    test "is refused when run_probe is pushed to the tests list", %{conn: conn, probe: probe} do
      {:ok, view, _html} = live(conn, probes_path(probe))

      log =
        capture_log(fn ->
          view |> with_target(@list) |> render_click("run_probe", %{"test-id" => probe.id})
          assert_refused(view, @probes_denied)
        end)

      assert_refusal_logged(log, "TestsListTab run_probe", probe.tenant_id)
      refute_started(view, "Running probe...")
      assert probe_executions(probe) == []
    end

    test "is refused when run_probe is pushed to the page", %{conn: conn, probe: probe} do
      {:ok, view, _html} = live(conn, probes_path(probe))

      log =
        capture_log(fn ->
          render_click(view, "run_probe", %{"test-id" => probe.id})
          assert_refused(view, @probes_denied)
        end)

      assert_refusal_logged(log, "TestsLive run_probe", probe.tenant_id)
      refute_started(view, "Running probe...")
      assert probe_executions(probe) == []
    end

    test "gets no Run control on a scenario", %{conn: conn, scenario: scenario} do
      {:ok, view, _html} = live(conn, scenarios_path())

      # Reading is untouched: the scenario's row is listed.
      assert has_element?(view, "#{@scenarios} [data-row-id='#{scenario.id}']")

      refute has_element?(view, run_scenario_button(scenario))
      refute has_element?(view, "[phx-click='run_scenario']")
    end

    test "is refused when run_scenario is pushed by hand", %{conn: conn, scenario: scenario} do
      {:ok, view, _html} = live(conn, scenarios_path())

      log =
        capture_log(fn ->
          view
          |> with_target(@scenarios)
          |> render_click("run_scenario", %{"scenario-id" => scenario.id})

          assert_refused(view, @scenarios_denied)
        end)

      assert_refusal_logged(log, "ScenariosTab run_scenario", scenario.tenant_id)
      refute_started(view, "Running scenario...")
      assert scenario_executions(scenario) == []
    end
  end

  for role <- ["test_admin", "tenant_admin"] do
    describe "a #{role}" do
      setup %{conn: conn, tenant: tenant} do
        {:ok, conn: sign_in(conn, tenant, unquote(role))}
      end

      test "gets Run Probe and the click runs the probe", %{conn: conn, probe: probe} do
        {:ok, view, _html} = live(conn, probes_path(probe))

        assert has_element?(view, run_probe_button(probe), "Run Probe")

        view |> element(run_probe_button(probe)) |> render_click()

        assert_started(view, "Running probe...")
        await_probe_execution(probe)
      end

      test "has run_probe accepted by the page", %{conn: conn, probe: probe} do
        {:ok, view, _html} = live(conn, probes_path(probe))

        render_click(view, "run_probe", %{"test-id" => probe.id})

        assert_started(view, "Running probe...")
        await_probe_execution(probe)
      end

      test "gets Run on a scenario and the click runs it", %{conn: conn, scenario: scenario} do
        {:ok, view, _html} = live(conn, scenarios_path())

        assert has_element?(view, run_scenario_button(scenario))

        view |> element(run_scenario_button(scenario)) |> render_click()

        assert_started(view, "Running scenario...")
        await_scenario_execution(scenario)
      end
    end
  end

  describe "a test_admin demoted while the page is open" do
    setup %{conn: conn, tenant: tenant} do
      user = MaskingFixtures.member(tenant, "test_admin")
      {:ok, conn: log_in_user(conn, user), user: user}
    end

    test "is refused at the Run Probe click", %{
      conn: conn,
      tenant: tenant,
      user: user,
      probe: probe
    } do
      {:ok, view, _html} = live(conn, probes_path(probe))
      assert has_element?(view, run_probe_button(probe))

      MaskingFixtures.set_role_unannounced(user, tenant, "log_viewer")

      log =
        capture_log(fn ->
          view |> element(run_probe_button(probe)) |> render_click()
          assert_refused(view, @probes_denied)
        end)

      assert_refusal_logged(log, "TestsListTab run_probe", probe.tenant_id)
      refute_started(view, "Running probe...")
      assert probe_executions(probe) == []
    end

    test "is refused at the scenario's Run click", %{
      conn: conn,
      tenant: tenant,
      user: user,
      scenario: scenario
    } do
      {:ok, view, _html} = live(conn, scenarios_path())
      assert has_element?(view, run_scenario_button(scenario))

      MaskingFixtures.set_role_unannounced(user, tenant, "log_viewer")

      log =
        capture_log(fn ->
          view |> element(run_scenario_button(scenario)) |> render_click()
          assert_refused(view, @scenarios_denied)
        end)

      assert_refusal_logged(log, "ScenariosTab run_scenario", scenario.tenant_id)
      refute_started(view, "Running scenario...")
      assert scenario_executions(scenario) == []
    end
  end
end
