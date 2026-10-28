defmodule AlterneraProxyWeb.TestsFeatureFlagEventsTest do
  @moduledoc """
  Probes and Scenarios are unfinished features behind runtime flags. Their
  buttons on /tests are hidden while the flags are off, and the events behind
  those buttons are refused too, so a crafted push cannot reach the code:
  `run_probe` (page and tests-list component), `show_add_to_scenario` and
  `add_test_to_scenario` (tests-list component).
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.{Scenario, Test}

  @list "#tests-list-tab-mocks_spies"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flags_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    mock =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Flag Mock", type: :mock, status_code: 200},
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{conn: log_in_user(conn, user), tenant: tenant, mock: mock}
  end

  defp create_scenario(tenant) do
    Scenario
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant.id, name: "Flag Scenario", steps: []},
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "with the probes flag off" do
    setup do
      set_feature_flag(:probes_enabled, false)
      :ok
    end

    test "the page refuses run_probe", %{conn: conn, mock: mock} do
      {:ok, view, _html} = live(conn, ~p"/tests")

      render_click(view, "run_probe", %{"test-id" => mock.id})

      assert_push_event(view, "notification", %{type: "error", message: "Probes are not enabled"})
    end

    test "the tests list refuses run_probe", %{conn: conn, mock: mock} do
      {:ok, view, _html} = live(conn, ~p"/tests")

      view |> with_target(@list) |> render_click("run_probe", %{"test-id" => mock.id})

      assert_push_event(view, "notification", %{type: "error", message: "Probes are not enabled"})
    end
  end

  describe "the Add to Scenario events" do
    test "are refused with the scenarios flag off", %{conn: conn, tenant: tenant, mock: mock} do
      set_feature_flag(:scenarios_enabled, false)
      scenario = create_scenario(tenant)
      {:ok, view, _html} = live(conn, ~p"/tests")

      view |> with_target(@list) |> render_click("show_add_to_scenario", %{"test-id" => mock.id})

      assert_push_event(view, "notification", %{
        type: "error",
        message: "Scenarios are not enabled"
      })

      refute render(view) =~ "Type: Mock"

      view
      |> with_target(@list)
      |> render_click("add_test_to_scenario", %{
        "scenario-id" => scenario.id,
        "step-type" => "enable_mock"
      })

      assert_push_event(view, "notification", %{
        type: "error",
        message: "Scenarios are not enabled"
      })

      assert Ash.get!(Scenario, scenario.id, authorize?: false, tenant: tenant.id).steps == []
    end

    test "open the modal with the scenarios flag on", %{conn: conn, mock: mock} do
      set_feature_flag(:scenarios_enabled, true)
      {:ok, view, _html} = live(conn, ~p"/tests")

      html =
        view
        |> with_target(@list)
        |> render_click("show_add_to_scenario", %{"test-id" => mock.id})

      assert html =~ "Type: Mock"
    end
  end
end
