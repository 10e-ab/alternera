defmodule ReactiveProxyWeb.TestsLiveCompiledLicenceLapseTest do
  @moduledoc """
  Nothing on the data plane checks the `:compiled_rules` licence, so compiled
  mocks and spies that were active when the licence lapsed keep serving. The
  compile panel used to disappear with the licence, and `set_active_version`
  had no licence check at all: the page could not revert, while a crafted
  event could still activate a compiled version.

  A write that moves back to the free-tier default is never gated: without
  the licence the panel stays (while anything compiled is stored or active)
  in a reduced mode that can apply None and delete versions, and nothing else.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Testing.TestsStorage

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Lapse Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Scoped to this test process and the LiveView it starts (`$callers`), so
  # the module stays async.
  defp lapse_licence, do: Licensing.put_test_override(:features, %{compiled_rules: false})

  defp compile_version(tenant, type, version) do
    :ok =
      TestsStorage.store_bytecode(
        tenant.id,
        version,
        "Lapse.#{type}.V#{version}",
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

  describe "without the licence, with a mock version active" do
    setup %{tenant: tenant} do
      compile_version(tenant, :mock, 1)
      compile_version(tenant, :mock, 2)
      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)
      lapse_licence()
      :ok
    end

    test "the panel renders in lapsed mode", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/tests")

      assert has_element?(view, "#tests-compile-panel[data-licensed='false']")
      assert has_element?(view, "#compiled-tests-lapsed-notice")
      assert has_element?(view, "#version-select-mock option[selected]", "Version 1")

      refute has_element?(view, "#compile-mocks-button")
      refute has_element?(view, "#compile-spies-button")
      refute has_element?(view, "#download-source-mock")
      # The picker stands on the active version: nothing to apply yet.
      refute has_element?(view, "#activate-version-mock")
      assert has_element?(view, "#delete-version-mock")
    end

    test "None can be selected and applied", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/tests")

      view
      |> form("#version-selector-form-mock", %{"version" => ""})
      |> render_change()

      view |> element("#activate-version-mock") |> render_click()

      assert active_version(tenant, :mock) == nil
      # Versions are still stored, so the panel stays for deleting them.
      assert has_element?(view, "#tests-compile-panel[data-licensed='false']")
      assert has_element?(view, "#version-select-mock option[selected]", "None")
    end

    test "another version can be selected but not applied", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/tests")

      view
      |> form("#version-selector-form-mock", %{"version" => "2"})
      |> render_change()

      refute has_element?(view, "#activate-version-mock")
      assert has_element?(view, "#delete-version-mock")
      assert active_version(tenant, :mock) == 1
    end

    test "a crafted set_active_version event for a version is refused", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, "/tests")

      render_click(view, "set_active_version", %{"version" => "2", "type" => "mock"})

      assert active_version(tenant, :mock) == 1
    end

    test "crafted compile and source events are refused", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/tests")

      render_click(view, "compile_mocks", %{})
      refute has_element?(view, "#compile-options-modal")

      render_click(view, "download_source", %{"version" => "1", "type" => "mock"})
      refute_push_event(view, "download", %{})
    end

    test "deleting the active version reverts to interpreted", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#delete-version-mock") |> render_click()

      assert active_version(tenant, :mock) == nil
      assert has_element?(view, "#tests-compile-panel[data-licensed='false']")
    end

    test "deleting the last stored version removes the panel", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#delete-version-mock") |> render_click()

      view
      |> form("#version-selector-form-mock", %{"version" => "2"})
      |> render_change()

      view |> element("#delete-version-mock") |> render_click()

      refute has_element?(view, "#tests-compile-panel")
    end
  end

  test "without the licence, an active spy version alone keeps the panel", %{
    conn: conn,
    tenant: tenant
  } do
    compile_version(tenant, :spy, 1)
    {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :spy, 1)
    lapse_licence()

    {:ok, view, _html} = live(conn, "/tests")

    assert has_element?(view, "#tests-compile-panel[data-licensed='false']")

    view
    |> form("#version-selector-form-spy", %{"version" => ""})
    |> render_change()

    view |> element("#activate-version-spy") |> render_click()

    assert active_version(tenant, :spy) == nil
  end

  test "without the licence and nothing stored, the panel is not rendered", %{
    conn: conn,
    tenant: tenant
  } do
    # A status row alone (compiled_enabled defaults to true) is not a reason
    # to show the panel: without an active version it does nothing.
    {:ok, _} = TestsStorage.set_compiled_enabled(tenant.id, true)
    lapse_licence()

    {:ok, view, _html} = live(conn, "/tests")

    refute has_element?(view, "#tests-compile-panel")
    refute has_element?(view, "#compile-mocks-button")
  end

  describe "with the licence" do
    test "the full panel renders with nothing stored", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/tests")

      assert has_element?(view, "#tests-compile-panel[data-licensed='true']")
      assert has_element?(view, "#compile-mocks-button")
      assert has_element?(view, "#compile-spies-button")
      refute has_element?(view, "#compiled-tests-lapsed-notice")
    end

    test "a version can be activated and its source downloaded", %{conn: conn, tenant: tenant} do
      compile_version(tenant, :mock, 1)
      compile_version(tenant, :mock, 2)
      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#download-source-mock") |> render_click()
      assert_push_event(view, "download", %{filename: "compiled_mocks_" <> _})

      view
      |> form("#version-selector-form-mock", %{"version" => "2"})
      |> render_change()

      view |> element("#activate-version-mock") |> render_click()

      # Bytecode <<1, 2, 3>> does not load; the activation is recorded anyway,
      # exactly as before this change.
      assert active_version(tenant, :mock) == 2
    end
  end
end
