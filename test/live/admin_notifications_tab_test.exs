defmodule ReactiveProxyWeb.AdminNotificationsTabTest do
  @moduledoc """
  Coverage for the Admin Panel's installation notifications tab
  (`Notification` rows with `tenant_id: nil`, e.g. secure-ingress endpoint
  certificate expiry), reached at `/admin?admin_tab=notifications`.

  Three things are worth pinning here beyond "the tab renders":

    * the authorization boundary is `ReactiveProxyWeb.AdminLive.mount/3`
      (super admin AND the `:super_admin_bypass` feature), shared with every
      other admin tab — so the refusal tests assert on the mount redirect,
      which is what the LiveView actually produces;
    * the `admin_tab` round trip: the tab must be reachable by deep link and
      by clicking the tab bar, which push_patches `admin_tab` into the URL; and
    * the list is scoped to `is_nil(tenant_id)`. An untenanted read of this
      `global? true` resource would otherwise see every tenant's
      notifications too, so a tenant-scoped row must never show up here — nor
      be reachable by a forged event carrying its id.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  require Ash.Query

  alias ReactiveProxy.Accounts.Notification
  alias ReactiveProxy.Monitoring.SystemNotifications

  @path "/admin?admin_tab=notifications"
  @tab_button "#admin-tabs [data-tab-item][phx-value-tab='notifications']"

  defp system, do: ReactiveProxy.SystemActor.new()

  defp create_notification(overrides) do
    attrs =
      Map.merge(
        %{
          tenant_id: nil,
          category: :certificate_expiry,
          severity: :warning,
          title: "Secure ingress certificate expiring",
          message: "The secure-ingress endpoint certificate expires in 14 days.",
          reference_id: "cert_expiry:secure_ingress:#{Ecto.UUID.generate()}"
        },
        overrides
      )

    Notification
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(actor: system())
  end

  # The shared test database can carry committed installation-scoped rows from
  # non-sandboxed runs, and this tab deliberately reads every one of them.
  # Clear them inside the test's sandbox transaction so each test starts from a
  # known slate; the delete is rolled back with everything else.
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
        email: "installation-notifications-admin-#{unique_id}@test.com",
        name: "Super Admin #{unique_id}",
        is_super_admin: true
      })

    # create_user/1 already creates the membership when current_tenant_id is
    # given — adding one explicitly trips the unique user/tenant index.
    member =
      create_user(%{
        email: "installation-notifications-member-#{unique_id}@test.com",
        name: "Member #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, super_admin: super_admin, member: member}
  end

  describe "access control (AdminLive's mount is the boundary)" do
    test "a super admin reaches the tab", %{conn: conn, super_admin: super_admin} do
      conn = log_in_user(conn, super_admin)

      assert {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#installation-notifications")
    end

    test "a non-super-admin is refused", %{conn: conn, member: member} do
      conn = log_in_user(conn, member)

      assert {:error, {:redirect, %{to: "/", flash: flash}}} = live(conn, @path)
      assert flash["error"] =~ "super admin"
    end

    test "an anonymous visitor is sent to sign in", %{conn: conn} do
      assert {:error, {:redirect, %{to: path}}} = live(conn, @path)
      assert path =~ "/sign-in"
    end
  end

  describe "tab selection" do
    setup %{conn: conn, super_admin: super_admin} do
      {:ok, conn: log_in_user(conn, super_admin)}
    end

    test "a deep link opens the notifications tab, not the default users tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#installation-notifications")
      refute has_element?(view, "#admin-users-table")
    end

    test "clicking the tab patches admin_tab into the URL and swaps the content", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/admin")

      refute has_element?(view, "#installation-notifications")

      view |> element(@tab_button) |> render_click()

      assert_patch(view, "/admin?admin_tab=notifications")
      assert has_element?(view, "#installation-notifications")
      refute has_element?(view, "#admin-users-table")
    end
  end

  describe "listing" do
    setup %{conn: conn, super_admin: super_admin} do
      {:ok, conn: log_in_user(conn, super_admin)}
    end

    test "an installation-scoped notification is listed", %{conn: conn} do
      notification = create_notification(%{})

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#notification-#{notification.id}")
      assert has_element?(view, "#installation-notifications-list")
      refute has_element?(view, "#installation-notifications-empty")
    end

    test "a tenant-scoped notification is NOT listed", %{conn: conn, tenant: tenant} do
      installation = create_notification(%{})

      tenant_scoped =
        create_notification(%{
          tenant_id: tenant.id,
          title: "Tenant CA certificate expiring",
          reference_id: "cert_expiry:tenant_cert:#{Ecto.UUID.generate()}"
        })

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#notification-#{installation.id}")
      refute has_element?(view, "#notification-#{tenant_scoped.id}")
    end

    test "newest notifications come first", %{conn: conn} do
      older = create_notification(%{title: "Older installation notice"})
      # inserted_at is microsecond-resolution, but make the ordering
      # unambiguous rather than relying on two same-microsecond inserts.
      Process.sleep(5)
      newer = create_notification(%{title: "Newer installation notice"})

      {:ok, view, _html} = live(conn, @path)

      # LazyHTML.query/2, NOT filter/2 — filter/2 only narrows the nodes
      # already in the collection (here just the fragment's root), so a
      # descendant selector through it silently matches nothing.
      ids =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#installation-notifications-list > div")
        |> LazyHTML.attribute("id")

      assert ids == ["notification-#{newer.id}", "notification-#{older.id}"]
    end

    test "the empty state reads as nothing to report", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#installation-notifications-empty")
      assert has_element?(view, "#installation-notifications-count", "0")
      refute has_element?(view, "#installation-notifications-list")
    end
  end

  describe "pagination" do
    setup %{conn: conn, super_admin: super_admin} do
      {:ok, conn: log_in_user(conn, super_admin)}
    end

    # Notifications are ordered newest first, so the oldest row is the one
    # pushed off page 1 — that is the row page 2 has to be holding.
    defp create_notifications(count) do
      Enum.map(1..count, fn n ->
        # inserted_at is microsecond-resolution; make the ordering unambiguous.
        Process.sleep(2)
        create_notification(%{title: "Installation notice #{n}"})
      end)
    end

    test "a full page shows no pagination control", %{conn: conn} do
      create_notifications(10)

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#installation-notifications-count", "10")
      refute has_element?(view, "[data-palette-pagination]")
    end

    test "an eleventh notification splits the list across two pages", %{conn: conn} do
      [oldest | _rest] = notifications = create_notifications(11)
      newest = List.last(notifications)

      {:ok, view, _html} = live(conn, @path)

      # The count badge reports the whole list, not the visible page.
      assert has_element?(view, "#installation-notifications-count", "11")
      assert has_element?(view, "[data-palette-pagination]")
      assert has_element?(view, "#notification-#{newest.id}")
      refute has_element?(view, "#notification-#{oldest.id}")

      view
      |> element("[data-palette-pagination] button[phx-value-page='2']")
      |> render_click()

      assert has_element?(view, "#notification-#{oldest.id}")
      refute has_element?(view, "#notification-#{newest.id}")
    end

    test "acknowledging a row on page 2 re-slices against the whole list", %{conn: conn} do
      [oldest | _rest] = create_notifications(11)

      {:ok, view, _html} = live(conn, @path)

      view
      |> element("[data-palette-pagination] button[phx-value-page='2']")
      |> render_click()

      view |> element("#acknowledge-notification-#{oldest.id}") |> render_click()

      # Still on page 2, still showing the row it just acknowledged — an
      # acknowledge must not silently bounce the reader back to page 1.
      assert has_element?(view, "#notification-#{oldest.id}")
      # The pill counts pending rows, and one was just acknowledged.
      assert has_element?(view, "#installation-notifications-count", "10 pending")
    end
  end

  describe "actions" do
    setup %{conn: conn, super_admin: super_admin} do
      {:ok, conn: log_in_user(conn, super_admin)}
    end

    test "acknowledging marks the notification and records the acting user", %{
      conn: conn,
      super_admin: super_admin
    } do
      notification = create_notification(%{})

      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#acknowledge-notification-#{notification.id}")

      view |> element("#acknowledge-notification-#{notification.id}") |> render_click()

      assert has_element?(view, "#notification-#{notification.id}-acknowledged")
      refute has_element?(view, "#acknowledge-notification-#{notification.id}")

      assert {:ok, reloaded} = Ash.get(Notification, notification.id, actor: system())
      assert reloaded.acknowledged
      assert reloaded.acknowledged_by_id == super_admin.id
    end

    test "deleting removes the notification and falls back to the empty state", %{conn: conn} do
      notification = create_notification(%{})

      {:ok, view, _html} = live(conn, @path)

      view |> element("#delete-notification-#{notification.id}") |> render_click()

      refute has_element?(view, "#notification-#{notification.id}")
      assert has_element?(view, "#installation-notifications-empty")
    end

    test "a tenant-scoped notification cannot be deleted through this tab", %{
      conn: conn,
      tenant: tenant
    } do
      tenant_scoped =
        create_notification(%{
          tenant_id: tenant.id,
          reference_id: "cert_expiry:tenant_cert:#{Ecto.UUID.generate()}"
        })

      {:ok, view, _html} = live(conn, @path)

      # The row is not rendered, so this is a forged event aimed straight at
      # the tab component — the id filter in the fetch helper is what stops
      # it, not the absence of a button.
      view
      |> with_target("#notifications-tab")
      |> render_click("delete", %{"id" => tenant_scoped.id})

      assert {:ok, _still_there} = Ash.get(Notification, tenant_scoped.id, actor: system())
    end
  end

  describe "real-time refresh" do
    setup %{conn: conn, super_admin: super_admin} do
      {:ok, conn: log_in_user(conn, super_admin)}
    end

    # The tab used to refresh only on page load, so a notification raised by a
    # monitor while an operator sat on this page stayed invisible. A
    # LiveComponent cannot subscribe to PubSub itself; the parent's revision
    # assign is how the broadcast reaches this list.
    test "a notification raised elsewhere appears without a reload", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#installation-notifications-empty")

      SystemNotifications.upsert(
        "system:tab_refresh_test",
        :error,
        "Port count not draining",
        "3192 ports are open."
      )

      assert render(view) =~ "Port count not draining"
      refute has_element?(view, "#installation-notifications-empty")
    end

    # Unlike the banner, this list keeps the row — it just gains a
    # "Recovered" marker, live, so an operator watching sees the condition
    # resolve rather than a row vanishing under them.
    test "a notification resolved elsewhere is marked Recovered without a reload", %{conn: conn} do
      notification =
        create_notification(%{
          reference_id: "system:tab_refresh_test",
          category: :system,
          title: "Port count not draining"
        })

      {:ok, view, _html} = live(conn, @path)
      assert render(view) =~ "Port count not draining"
      refute has_element?(view, "#notification-#{notification.id}-resolved")

      SystemNotifications.resolve("system:tab_refresh_test")

      assert has_element?(view, "#notification-#{notification.id}-resolved")
      assert render(view) =~ "Port count not draining"
    end

    # The point of keeping the row: an operator who was away can still see
    # that something broke and then came back.
    test "a recovered notification stays listed, marked Recovered", %{conn: conn} do
      notification =
        create_notification(%{
          reference_id: "system:tab_refresh_test",
          category: :system,
          title: "Port count not draining"
        })

      SystemNotifications.resolve("system:tab_refresh_test")

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#notification-#{notification.id}")
      assert has_element?(view, "#notification-#{notification.id}-resolved")
      refute has_element?(view, "#installation-notifications-empty")
    end

    test "acknowledging here reaches another open session", %{conn: conn, super_admin: admin} do
      notification = create_notification(%{})

      {:ok, view, _html} = live(conn, @path)
      {:ok, other, _html} = live(log_in_user(build_conn(), admin), @path)

      assert has_element?(other, "#acknowledge-notification-#{notification.id}")

      view |> element("#acknowledge-notification-#{notification.id}") |> render_click()

      refute has_element?(other, "#acknowledge-notification-#{notification.id}")
    end
  end
end
