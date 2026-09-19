defmodule ReactiveProxyWeb.RoutingRulesLive.CompiledRulesLicenceLapseTest do
  @moduledoc """
  Nothing on the data plane checks the `:compiled_rules` licence, so a
  compiled version that was active when the licence lapsed keeps serving.
  The compilation bar used to disappear with the licence, which left no way
  to switch back to interpreted mode from the page.

  A write that moves back to the free-tier default is never gated: without
  the licence the bar stays (while anything compiled is stored or active) in
  a reduced mode that can apply None and delete versions, and nothing else.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.RoutingRules.Storage

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Lapse Tenant #{System.unique_integer([:positive])}"})

    admin_user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, admin_user), tenant: tenant}
  end

  # Scoped to this test process and the LiveView it starts (`$callers`), so
  # the module stays async.
  defp lapse_licence, do: Licensing.put_test_override(:features, %{compiled_rules: false})

  defp compile_version(tenant, version) do
    :ok =
      Storage.store_bytecode(tenant.id, version, :"Lapse.V#{version}", <<1, 2, 3>>, "src", %{})

    {:ok, _status} = Storage.record_successful_compilation(tenant.id, version, 1_000)
  end

  defp active_version(tenant) do
    {:ok, status} = Storage.get_compilation_status(tenant.id)
    status.active_version
  end

  describe "without the licence, with a version active" do
    setup %{tenant: tenant} do
      compile_version(tenant, 1)
      compile_version(tenant, 2)
      {:ok, _} = Storage.set_active_version(tenant.id, 1)
      lapse_licence()
      :ok
    end

    test "the bar renders in lapsed mode", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      assert has_element?(view, "#compilation-status-bar[data-licensed='false']")
      assert has_element?(view, "#compiled-rules-lapsed-notice", "Version 1 keeps serving")
      assert has_element?(view, "#version-select option[selected]", "Version 1")

      refute has_element?(view, "#compile-rules-button")
      refute has_element?(view, "#download-source-button")
      # The picker stands on the active version: nothing to apply yet.
      refute has_element?(view, "#activate-version-button")
      assert has_element?(view, "#delete-version-button")
    end

    test "None can be selected and applied", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      view |> form("#version-selector-form", %{"version" => ""}) |> render_change()
      assert has_element?(view, "#activate-version-button")

      view |> element("#activate-version-button") |> render_click()

      assert active_version(tenant) == nil
      # Versions are still stored, so the bar stays for deleting them.
      assert has_element?(view, "#compilation-status-bar[data-licensed='false']")
      assert has_element?(view, "#compiled-rules-lapsed-notice", "served interpreted")
      assert has_element?(view, "#version-select option[selected]", "None")
    end

    test "another version can be selected but not applied", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      view |> form("#version-selector-form", %{"version" => "2"}) |> render_change()

      refute has_element?(view, "#activate-version-button")
      assert has_element?(view, "#delete-version-button")
      assert active_version(tenant) == 1
    end

    test "a crafted set_active_version event for a version is refused", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, "/routing-rules")

      render_click(view, "set_active_version", %{"version" => "2"})

      assert active_version(tenant) == 1
      assert has_element?(view, "#version-select option[selected]", "Version 1")
    end

    test "crafted compile and source events are refused", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      render_click(view, "show_compile_modal", %{})
      refute has_element?(view, "#compile-options-modal")

      render_click(view, "compile_rules", %{})
      refute has_element?(view, "[data-compilation-status='compiling']")

      render_click(view, "download_source", %{"version" => "1"})
      refute_push_event(view, "download", %{})

      {:ok, status} = Storage.get_compilation_status(tenant.id)
      assert Enum.sort(status.available_versions) == [1, 2]
    end

    test "deleting the active version reverts to interpreted", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      view |> element("#delete-version-button") |> render_click()

      assert active_version(tenant) == nil
      {:ok, status} = Storage.get_compilation_status(tenant.id)
      assert status.available_versions == [2]
      assert has_element?(view, "#compilation-status-bar[data-licensed='false']")
    end

    test "deleting the last stored version removes the bar", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      view |> element("#delete-version-button") |> render_click()
      view |> form("#version-selector-form", %{"version" => "2"}) |> render_change()
      view |> element("#delete-version-button") |> render_click()

      refute has_element?(view, "#compilation-status-bar")
    end
  end

  test "without the licence and nothing stored, the bar is not rendered", %{conn: conn} do
    lapse_licence()

    {:ok, view, _html} = live(conn, "/routing-rules")

    refute has_element?(view, "#compilation-status-bar")
    refute has_element?(view, "#compile-rules-button")
  end

  test "without the licence, stored but inactive versions keep the bar for deletion", %{
    conn: conn,
    tenant: tenant
  } do
    compile_version(tenant, 1)
    lapse_licence()

    {:ok, view, _html} = live(conn, "/routing-rules")

    assert has_element?(view, "#compilation-status-bar[data-licensed='false']")
    assert has_element?(view, "#compiled-rules-lapsed-notice", "served interpreted")
    refute has_element?(view, "#compile-rules-button")
  end

  describe "with the licence" do
    test "the full bar renders with nothing stored", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      assert has_element?(view, "#compilation-status-bar[data-licensed='true']")
      assert has_element?(view, "#compile-rules-button")
      refute has_element?(view, "#compiled-rules-lapsed-notice")
    end

    test "a version can be activated and its source downloaded", %{conn: conn, tenant: tenant} do
      compile_version(tenant, 1)
      compile_version(tenant, 2)
      {:ok, _} = Storage.set_active_version(tenant.id, 1)

      {:ok, view, _html} = live(conn, "/routing-rules")

      view |> element("#download-source-button") |> render_click()
      assert_push_event(view, "download", %{filename: "routing_rules_" <> _})

      view |> form("#version-selector-form", %{"version" => "2"}) |> render_change()
      view |> element("#activate-version-button") |> render_click()

      assert active_version(tenant) == 2
    end
  end

  test "a non-admin never sees the bar and cannot revert", %{tenant: tenant} do
    compile_version(tenant, 1)
    {:ok, _} = Storage.set_active_version(tenant.id, 1)

    # create_user/1 with a current tenant always makes a tenant admin, so the
    # lesser membership is built by hand.
    member =
      create_user(%{
        email: "viewer_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!"
      })

    create_membership(member, tenant, "log_viewer")

    member =
      Ash.update!(member, %{current_tenant_id: tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    conn = log_in_user(build_conn(), member)
    {:ok, view, _html} = live(conn, "/routing-rules")

    refute has_element?(view, "#compilation-status-bar")

    render_click(view, "set_active_version", %{"version" => ""})
    assert active_version(tenant) == 1
  end
end
