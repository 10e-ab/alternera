defmodule AlterneraProxyWeb.TestsLiveCompiledWriteAccessTest do
  @moduledoc """
  Which compiled version answers live traffic is a test write: it decides what
  the tenant's mocks and spies do. The compile panel's events checked only the
  licence, and `TestsStorage` writes as the system actor, so no resource
  policy stood behind them either: a `log_viewer` could compile, activate,
  switch off or delete versions with a crafted event. They now need the role
  every other test write needs (`AlterneraProxyWeb.TestWriteAccess`).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.TestsStorage

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Compiled Access #{System.unique_integer([:positive])}"})
    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    viewer =
      Ash.update!(viewer, %{current_tenant_id: tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    compile_version(tenant, :mock, 1)
    compile_version(tenant, :mock, 2)
    {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)

    {:ok, conn: log_in_user(conn, viewer), tenant: tenant}
  end

  defp compile_version(tenant, type, version) do
    :ok =
      TestsStorage.store_bytecode(
        tenant.id,
        version,
        "Access.#{type}.V#{version}",
        <<1, 2, 3>>,
        "src",
        %{test_type: type}
      )

    {:ok, _status} =
      TestsStorage.record_successful_compilation_by_type(tenant.id, type, version, "hash", 1_000)
  end

  defp active_version(tenant, type) do
    {:ok, version} = TestsStorage.get_active_version_by_type(tenant.id, type)
    version
  end

  test "a log_viewer is not offered the controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tests")

    refute has_element?(view, "#compile-mocks-button")
    refute has_element?(view, "#delete-version-mock")

    view
    |> form("#version-selector-form-mock", %{"version" => "2"})
    |> render_change()

    refute has_element?(view, "#activate-version-mock")
  end

  test "crafted events from a log_viewer change nothing", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, "/tests")

    render_click(view, "set_active_version", %{"version" => "2", "type" => "mock"})
    assert active_version(tenant, :mock) == 1

    render_click(view, "set_active_version", %{"version" => "", "type" => "mock"})
    assert active_version(tenant, :mock) == 1

    render_click(view, "delete_version", %{"version" => "2", "type" => "mock"})
    assert {:ok, [_, _]} = TestsStorage.list_versions_by_type(tenant.id, :mock)

    {:ok, before} = TestsStorage.get_compilation_status(tenant.id)
    render_click(view, "toggle_compiled_enabled", %{})
    {:ok, status} = TestsStorage.get_compilation_status(tenant.id)
    assert status.compiled_enabled == before.compiled_enabled

    render_click(view, "compile_mocks", %{})
    refute has_element?(view, "#compile-options-form")

    render_submit(view, "submit_compile", %{"compile" => %{"scope" => "all"}})
    assert {:ok, [_, _]} = TestsStorage.list_versions_by_type(tenant.id, :mock)
  end
end
