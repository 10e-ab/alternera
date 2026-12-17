defmodule AlterneraWeb.ObservatoryFeatureFlagDetailTest do
  @moduledoc """
  A run's detail page and the compare page follow the Observatory's
  feature flag as the dashboard does: with the Observatory off they send
  the user away instead of showing a run's raw runner output.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Observatory.TestRun

  @actor Alternera.SystemActor.new()

  defp observatory(enabled?) do
    features = Application.get_env(:alternera, :features, %{})

    Alternera.Licensing.put_test_override(
      :features,
      Map.put(features, :observatory_enabled, enabled?)
    )
  end

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Obs Flag #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "obs_flag_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    run =
      TestRun.create!(
        %{type: :system, trigger: :manual, git_sha: "abc", git_branch: "main"},
        actor: @actor
      )

    {:ok, conn: log_in_user(conn, user), run: run}
  end

  test "with the Observatory off, a run's page and compare redirect home", %{conn: conn, run: run} do
    observatory(false)

    assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, "/observatory/runs/#{run.id}")

    assert {:error, {:live_redirect, %{to: "/"}}} =
             live(conn, "/observatory/compare?run1=#{run.id}&run2=#{run.id}")
  end

  test "with the Observatory on, a run's page is shown", %{conn: conn, run: run} do
    observatory(true)

    assert {:ok, _view, html} = live(conn, "/observatory/runs/#{run.id}")
    assert html =~ String.slice(run.id, 0, 8)
  end
end
