defmodule AlterneraProxyWeb.InstallationBannerTest do
  @moduledoc """
  Coverage for installation-scoped notifications in the global layout banner
  (`specs/034-critical-system-event/contracts/system_notifications.md` §4,
  invariant I7).

  A system notification that only appears at `/admin?admin_tab=notifications`
  is one an operator finds after they already went looking. The banner is what
  makes a port leak or a dead listener reach someone who was doing something
  else — so what matters here is who sees it, that it arrives without a
  reload, and that acknowledging it works from the banner.

  The tenant-row assertions are the regression guard: the acknowledge handler
  had to stop being tenant-scoped to reach these rows at all, and tenant rows
  must keep behaving exactly as they did.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.Notification
  alias AlterneraProxy.Monitoring.SystemNotifications

  @path "/monitor"
  @ref "system:banner_test"

  defp system, do: AlterneraProxy.SystemActor.new()

  defp create_installation_notification(overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          tenant_id: nil,
          category: :system,
          severity: :error,
          title: "Port count not draining",
          message: "3192 ports are open and the count has not dropped.",
          reference_id: @ref,
          link: "/admin?admin_tab=notifications",
          link_text: "View system notifications"
        },
        overrides
      )

    Notification
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(actor: system())
  end

  defp create_tenant_notification(tenant_id) do
    Notification
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant_id,
      category: :security,
      severity: :warning,
      title: "Tenant scoped warning",
      message: "This one belongs to a tenant.",
      reference_id: "tenant_banner_test"
    })
    |> Ash.create!(actor: system(), tenant: tenant_id)
  end

  # Committed installation rows from non-sandboxed runs would otherwise leak
  # into the banner; the delete rolls back with the test.
  defp clear_installation_notifications do
    Notification
    |> Ash.Query.filter(is_nil(tenant_id))
    |> Ash.bulk_destroy!(:destroy, %{}, actor: system(), return_errors?: true)
  end

  setup do
    clear_installation_notifications()

    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    super_admin =
      create_user(%{
        email: "banner-admin-#{unique_id}@test.com",
        name: "Banner Admin #{unique_id}",
        is_super_admin: true,
        current_tenant_id: tenant.id
      })

    member =
      create_user(%{
        email: "banner-member-#{unique_id}@test.com",
        name: "Banner Member #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, super_admin: super_admin, member: member}
  end

  describe "who sees installation notifications" do
    test "a super admin sees them in the banner", %{conn: conn, super_admin: super_admin} do
      notification = create_installation_notification()

      {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)

      assert render(view) =~ "Port count not draining"
      assert has_element?(view, "[phx-value-id='#{notification.id}']")
    end

    # These are properties of the node, not of anyone's traffic. A tenant user
    # can neither act on them nor should they see the node's internals.
    test "a tenant member never sees them", %{conn: conn, member: member} do
      create_installation_notification()

      {:ok, view, _html} = live(log_in_user(conn, member), @path)

      refute render(view) =~ "Port count not draining"
    end

    # The roots Mozilla removed raise one row for the installation and one
    # per tenant (`TrustStore`), naming the same roots: one banner, not two.
    test "a super admin sees a tenant's echo of an installation row once", %{
      conn: conn,
      super_admin: super_admin,
      tenant: tenant
    } do
      meta = %{"fingerprints" => ["aa", "bb"]}
      create_installation_notification(%{title: "Roots still trusted", metadata: meta})

      echo =
        Notification
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          category: :security,
          severity: :error,
          title: "Roots still trusted",
          message: "This tenant's upstream dials still trust them.",
          reference_id: @ref,
          metadata: meta
        })
        |> Ash.create!(actor: system(), tenant: tenant.id)

      {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)

      refute has_element?(view, "[phx-value-id='#{echo.id}']")
      refute render(view) =~ "This tenant's upstream dials still trust them."
    end

    test "a tenant row naming other roots than the installation's still shows", %{
      conn: conn,
      super_admin: super_admin,
      tenant: tenant
    } do
      create_installation_notification(%{metadata: %{"fingerprints" => ["aa", "bb"]}})

      other =
        Notification
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          category: :security,
          severity: :error,
          title: "Fewer roots still trusted",
          message: "Only some.",
          reference_id: @ref,
          metadata: %{"fingerprints" => ["aa"]}
        })
        |> Ash.create!(actor: system(), tenant: tenant.id)

      {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)
      assert has_element?(view, "[phx-value-id='#{other.id}']")
    end

    test "a tenant member still sees their own tenant's notifications", %{
      conn: conn,
      member: member,
      tenant: tenant
    } do
      create_tenant_notification(tenant.id)

      {:ok, view, _html} = live(log_in_user(conn, member), @path)

      assert render(view) =~ "Tenant scoped warning"
    end
  end

  # The licence row is the one installation-scoped notification the seeded
  # admin must reach in Free mode, where `super_admin_bypass` is off and
  # every other installation row stays hidden from them.
  describe "the licence row in Free mode" do
    setup do
      AlterneraProxy.Licensing.put_test_override(:pro, false)
      :ok
    end

    test "the seeded admin sees and can dismiss it, and nothing else", %{
      conn: conn,
      super_admin: super_admin
    } do
      create_installation_notification()

      license_row =
        create_installation_notification(%{
          category: :license,
          reference_id: "license_expiry",
          title: "License expiring",
          message: "License lic_x expires in 3 days."
        })

      {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)

      assert render(view) =~ "License expiring"
      refute render(view) =~ "Port count not draining"

      view
      |> element("[phx-click='acknowledge_notification'][phx-value-id='#{license_row.id}']")
      |> render_click()

      assert Ash.get!(Notification, license_row.id, actor: system(), authorize?: false).acknowledged
    end

    test "a tenant member still sees nothing installation-scoped", %{conn: conn, member: member} do
      create_installation_notification(%{category: :license, reference_id: "license_expiry"})

      {:ok, view, _html} = live(log_in_user(conn, member), @path)

      refute render(view) =~ "Port count not draining"
    end
  end

  # `:error` must outrank `:warning`. Both Elixir term order and Postgres text
  # order put these alphabetically (`:error < :info < :warning`), so a plain
  # descending sort on the atom would list warnings first.
  test "an error is banner-ordered above a warning", %{conn: conn, super_admin: super_admin} do
    create_installation_notification(%{
      severity: :warning,
      title: "Host resources degraded",
      reference_id: "system:ordering_warning"
    })

    create_installation_notification(%{
      severity: :error,
      title: "Proxy listener down",
      reference_id: "system:ordering_error"
    })

    {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)
    html = render(view)

    error_at = :binary.match(html, "Proxy listener down") |> elem(0)
    warning_at = :binary.match(html, "Host resources degraded") |> elem(0)

    assert error_at < warning_at, "the error must render above the warning"
  end

  describe "real-time updates" do
    test "a raised notification reaches an open session without a reload", %{
      conn: conn,
      super_admin: super_admin
    } do
      {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)
      refute render(view) =~ "Port count not draining"

      SystemNotifications.upsert(
        @ref,
        :error,
        "Port count not draining",
        "3192 ports are open and the count has not dropped."
      )

      assert render(view) =~ "Port count not draining"
    end

    test "a resolved notification disappears without a reload", %{
      conn: conn,
      super_admin: super_admin
    } do
      create_installation_notification()

      {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)
      assert render(view) =~ "Port count not draining"

      SystemNotifications.resolve(@ref)

      refute render(view) =~ "Port count not draining"
    end

    # The row is kept as history for the admin list, but a recovered
    # condition is not something to keep nagging an operator about.
    test "a resolved notification never reappears in the banner on a fresh mount", %{
      conn: conn,
      super_admin: super_admin
    } do
      create_installation_notification()
      SystemNotifications.resolve(@ref)

      {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)

      refute render(view) =~ "Port count not draining"
    end

    test "a recurrence after recovery is shown again", %{conn: conn, super_admin: super_admin} do
      create_installation_notification()
      SystemNotifications.resolve(@ref)

      {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)
      refute render(view) =~ "Port count not draining"

      SystemNotifications.upsert(
        @ref,
        :error,
        "Port count not draining",
        "it is back"
      )

      assert render(view) =~ "Port count not draining"
    end
  end

  describe "acknowledging from the banner" do
    test "an installation notification can be dismissed", %{
      conn: conn,
      super_admin: super_admin
    } do
      notification = create_installation_notification()

      {:ok, view, _html} = live(log_in_user(conn, super_admin), @path)

      view
      |> element("[phx-click='acknowledge_notification'][phx-value-id='#{notification.id}']")
      |> render_click()

      refute render(view) =~ "Port count not draining"

      assert Ash.get!(Notification, notification.id, actor: system(), authorize?: false).acknowledged
    end

    test "dismissing reaches a second open session", %{conn: conn, super_admin: super_admin} do
      notification = create_installation_notification()

      {:ok, first, _html} = live(log_in_user(conn, super_admin), @path)
      {:ok, second, _html} = live(log_in_user(build_conn(), super_admin), @path)

      assert render(second) =~ "Port count not draining"

      first
      |> element("[phx-click='acknowledge_notification'][phx-value-id='#{notification.id}']")
      |> render_click()

      refute render(second) =~ "Port count not draining"
    end

    # The fetch behind this handler is untenanted and runs as the system
    # actor, which bypasses every Ash policy — so the handler's own scope
    # check is the only thing standing between a tenant member and everyone
    # else's notifications. These pin it.
    test "a tenant member cannot acknowledge an installation notification", %{
      conn: conn,
      member: member
    } do
      notification = create_installation_notification()

      {:ok, view, _html} = live(log_in_user(conn, member), @path)

      render_hook(view, "acknowledge_notification", %{"id" => notification.id})

      refute Ash.get!(Notification, notification.id, actor: system(), authorize?: false).acknowledged
    end

    test "a tenant member cannot acknowledge another tenant's notification", %{
      conn: conn,
      member: member,
      tenant: tenant
    } do
      other_tenant = create_tenant()
      theirs = create_tenant_notification(other_tenant.id)
      mine = create_tenant_notification(tenant.id)

      {:ok, view, _html} = live(log_in_user(conn, member), @path)

      render_hook(view, "acknowledge_notification", %{"id" => theirs.id})

      refute Ash.get!(Notification, theirs.id,
               actor: system(),
               authorize?: false,
               tenant: other_tenant.id
             ).acknowledged

      # Positive control: the same event on their OWN notification must work,
      # or the refusals above would pass simply because nothing was wired up.
      render_hook(view, "acknowledge_notification", %{"id" => mine.id})

      assert Ash.get!(Notification, mine.id,
               actor: system(),
               authorize?: false,
               tenant: tenant.id
             ).acknowledged
    end

    # Regression guard: the handler stopped being tenant-scoped so it could
    # reach installation rows. Tenant rows must not have changed at all.
    test "a tenant notification is still dismissed the way it always was", %{
      conn: conn,
      member: member,
      tenant: tenant
    } do
      notification = create_tenant_notification(tenant.id)

      {:ok, view, _html} = live(log_in_user(conn, member), @path)
      assert render(view) =~ "Tenant scoped warning"

      view
      |> element("[phx-click='acknowledge_notification'][phx-value-id='#{notification.id}']")
      |> render_click()

      refute render(view) =~ "Tenant scoped warning"

      assert Ash.get!(Notification, notification.id,
               actor: system(),
               authorize?: false,
               tenant: tenant.id
             ).acknowledged
    end
  end
end
