defmodule AlterneraProxyWeb.Tests.ScenarioRunResultTest do
  @moduledoc """
  A scenario run by hand from the Scenarios tab runs in a Task, which reports
  `{:scenario_complete, id, execution}` or `{:scenario_error, id, error}` back
  to `AlterneraProxyWeb.TestsLive`. The page turns that into a notification
  with the run's result and refreshes the scenario's row, so the user sees the
  outcome and not only "Running scenario...".

  The scenario has no steps, so nothing leaves the machine.
  """

  # async: false — the scenario run is a Task of the page that writes to the
  # database after the click returns.
  use AlterneraProxyWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Testing.{Scenario, ScenarioExecution}

  @notify_timeout 5_000

  setup %{conn: conn} do
    # The test env runs at `level: :none`. A module-scoped level lets the
    # page's own error log through without unmuting anything else.
    Logger.put_module_level(AlterneraProxyWeb.TestsLive, :error)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.TestsLive) end)

    set_feature_flag(:scenarios_enabled, true)

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    scenario =
      Scenario
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Run result scenario #{System.unique_integer([:positive])}",
          steps: []
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    conn = log_in_user(conn, MaskingFixtures.member(tenant, "test_admin"))

    {:ok, conn: conn, tenant: tenant, scenario: scenario}
  end

  # Executions live in partitioned tables that refuse an unbounded read.
  defp scenario_executions(scenario) do
    since = DateTime.add(DateTime.utc_now(), -300, :second)

    ScenarioExecution
    |> Ash.Query.filter(scenario_id == ^scenario.id and inserted_at >= ^since)
    |> Ash.read!(authorize?: false, tenant: scenario.tenant_id)
  end

  defp row(scenario), do: "tr[data-row-id='#{scenario.id}']"

  defp run_button(scenario),
    do: "button[phx-click='run_scenario'][phx-value-scenario-id='#{scenario.id}']"

  defp run_scenario(view, scenario) do
    view |> element(run_button(scenario)) |> render_click()

    assert_push_event(
      view,
      "notification",
      %{type: "info", message: "Running scenario..."},
      @notify_timeout
    )
  end

  test "a finished run is reported with its result", %{conn: conn, scenario: scenario} do
    {:ok, view, _html} = live(conn, "/tests?tests_tab=scenarios")

    row = row(scenario)
    assert has_element?(view, row, "Never")

    run_scenario(view, scenario)

    assert_push_event(
      view,
      "notification",
      %{type: "success", message: message},
      @notify_timeout
    )

    assert [%{execution_result: result}] = scenario_executions(scenario)
    assert message == "Scenario completed: #{result}"

    # The row's Last Run column shows the run, without a reload.
    refute has_element?(view, row, "Never")
    assert has_element?(view, row, to_string(result))
  end

  test "a run that fails is reported as an error and logged", %{conn: conn, scenario: scenario} do
    {:ok, view, _html} = live(conn, "/tests?tests_tab=scenarios")

    log =
      capture_log([level: :error], fn ->
        send(view.pid, {:scenario_error, scenario.id, :boom})

        assert_push_event(
          view,
          "notification",
          %{type: "error", message: "Scenario failed"},
          @notify_timeout
        )
      end)

    assert log =~ "Scenario #{scenario.id} failed: :boom"
    refute log =~ "unexpected message"
  end

  test "a scenario deleted before the run is reported as not found", %{
    conn: conn,
    scenario: scenario
  } do
    {:ok, view, _html} = live(conn, "/tests?tests_tab=scenarios")

    Ash.destroy!(scenario, authorize?: false, tenant: scenario.tenant_id)

    capture_log(fn ->
      view |> element(run_button(scenario)) |> render_click()

      assert_push_event(
        view,
        "notification",
        %{type: "error", message: "Scenario not found"},
        @notify_timeout
      )
    end)

    assert scenario_executions(scenario) == []
  end
end
