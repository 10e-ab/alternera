defmodule AlterneraWeb.EnvironmentPickerTest do
  @moduledoc """
  The header's environment picker (`AlterneraWeb.EnvironmentPicker`):
  the `environment` URL parameter, checked against the tenant's
  environments, shown with the licence only, and followed by the pipelines
  list, the Releases tab and the Executions filter.

  async: false — the licence is overridden for the whole node, and release
  control is read from the shared SettingsCache.
  """
  use AlterneraWeb.ConnCase, async: false

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Licensing
  alias Alternera.Testing.Environment

  setup %{conn: conn} do
    licence(true)
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    qa =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "QA", source: :releases, color: "#10B981"},
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false)

    %{conn: log_in_user(conn, user), tenant: tenant, user: user, qa: qa}
  end

  defp licence(enabled?) do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: enabled?})
    )
  end

  test "names the environment the URL picks, and links keep the page's parameters", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines?pipelines_tab=releases&environment=#{ctx.qa.id}")

    assert view |> element("#environment-picker-current") |> render() =~ "QA"
    assert has_element?(view, "#release-environment-picked")

    assert view |> element("#environment-picker-none") |> render() =~
             "pipelines_tab=releases&amp;environment=none"

    href = view |> element("#environment-picker-any") |> render()
    assert href =~ "pipelines_tab=releases"
    refute href =~ "environment="
  end

  test "an id that is not the tenant's picks nothing", ctx do
    other = create_tenant()

    foreign =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Theirs", source: :saves}, tenant: other.id)
      |> Ash.create!(authorize?: false)

    {:ok, view, _html} = live(ctx.conn, "/pipelines?environment=#{foreign.id}")
    assert view |> element("#environment-picker-current") |> render() =~ "Any environment"
  end

  test "none picks the default environment, Live", ctx do
    {:ok, view, _html} = live(ctx.conn, "/pipelines?environment=none")
    assert view |> element("#environment-picker-current") |> render() =~ "Live"
  end

  test "the Executions filter starts from the picker", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines?pipelines_tab=executions&environment=#{ctx.qa.id}")

    assert has_element?(
             view,
             ~s(#pipeline-executions-environment option[value="#{ctx.qa.id}"][selected])
           )
  end

  test "no picker without the licence", ctx do
    licence(false)
    {:ok, view, _html} = live(ctx.conn, "/pipelines?environment=#{ctx.qa.id}")
    refute has_element?(view, "#environment-picker")
  end
end
