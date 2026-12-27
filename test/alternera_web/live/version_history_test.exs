defmodule AlterneraWeb.VersionHistoryTest do
  @moduledoc """
  Tests for the VersionHistory LiveComponent, as the tests list's History
  modal and the tenant settings render it, and for the test editor's tab.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [live_test_editor: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  require Ash.Query

  alias Alternera.Testing.Test
  alias Alternera.Testing.Test.Version, as: TestVersion
  alias AshPostgres.DataLayer.Info, as: DataLayerInfo

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "version-history-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  defp create_test(tenant, attrs) do
    default_attrs = %{
      name: "Test #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      tenant_id: tenant.id,
      conditions: %{},
      response_headers: %{}
    }

    Test
    |> Ash.Changeset.for_create(:create, Map.merge(default_attrs, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "version history in test editor" do
    test "history button is visible for existing test", %{conn: conn, user: user, tenant: tenant} do
      test = create_test(tenant, %{name: "History Test"})
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{test.id}/edit")

      assert has_element?(view, "#p0-test-tab-history", "History")
    end

    test "clicking history shows version timeline", %{conn: conn, user: user, tenant: tenant} do
      test = create_test(tenant, %{name: "History Timeline Test"})
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{test.id}/edit")

      # Click the history button
      html =
        view
        |> element("#p0-test-tab-history")
        |> render_click()

      # Should show the version history component with at least the create version
      assert html =~ "History"
      assert html =~ "create"
    end

    test "version history shows create version after test creation", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      test = create_test(tenant, %{name: "Created Test"})
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{test.id}/edit")

      # Toggle history on
      view |> element("#p0-test-tab-history") |> render_click()

      html = render(view)
      assert html =~ "create"
      assert html =~ "fields"
    end

    test "a version's row says its time with the zone, and its action once", %{
      conn: conn,
      tenant: tenant
    } do
      test = create_test(tenant, %{name: "Row Test"})

      user =
        create_user(%{
          email: "history-zone-#{System.unique_integer([:positive])}@example.com",
          current_tenant_id: tenant.id,
          role: :tenant_admin,
          timezone: "Asia/Tokyo"
        })

      {:ok, view, _html} = live(log_in_user(conn, user), "/tests/#{test.id}/history")

      assert render(view) =~ " JST"
      refute has_element?(view, "#test-history-modal span.font-mono", "create")
    end

    test "version history shows update version after test update", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      test = create_test(tenant, %{name: "Update Tracking Test"})

      # Update the test to create a second version
      test
      |> Ash.Changeset.for_update(:update, %{status_code: 404},
        tenant: tenant.id,
        actor: user
      )
      |> Ash.update!(tenant: tenant.id)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{test.id}/edit")

      view |> element("#p0-test-tab-history") |> render_click()

      html = render(view)
      # Should show both create and update versions
      assert html =~ "create"
      assert html =~ "update"
    end
  end

  describe "restore failure" do
    # A restore that Ash refuses used to be logged and otherwise vanish; the
    # page now flashes the failure.
    test "a version the resource rejects flashes an error", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      test = create_test(tenant, %{name: "Restore Failure Test"})

      test
      |> Ash.Changeset.for_update(:update, %{status_code: 404}, tenant: tenant.id, actor: user)
      |> Ash.update!(tenant: tenant.id)

      table = DataLayerInfo.table(TestVersion)

      [version | _] =
        TestVersion
        |> Ash.Query.filter(version_source_id == ^test.id)
        |> Ash.Query.sort(version_inserted_at: :desc)
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      # A value the attribute cannot cast, so restoring this snapshot must fail.
      import Ecto.Query, only: [from: 2]

      {1, _} =
        Alternera.Repo.update_all(
          from(v in table, where: v.id == ^Ecto.UUID.dump!(version.id)),
          set: [changes: %{"enabled" => "not-a-boolean"}]
        )

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tests/#{test.id}/history")

      # Restore sits inside the version's expanded changes.
      view
      |> element("button[phx-click='toggle_expand'][phx-value-version-id='#{version.id}']")
      |> render_click()

      view
      |> element("button[phx-click='restore_version'][phx-value-version-id='#{version.id}']")
      |> render_click()

      assert_push_event(view, "notification", %{
        type: "error",
        message: "Failed to restore version"
      })

      assert Ash.get!(Test, test.id, tenant: tenant.id, authorize?: false).enabled
    end
  end

  # Spec 061: a live Tests or Pipelines list does not mark its own writes,
  # and a restore made from the page is one of them.
  describe "restoring a test version from the page" do
    test "names the page as the change's origin", %{conn: conn, user: user, tenant: tenant} do
      test = create_test(tenant, %{name: "Restore Origin Test"})

      test
      |> Ash.Changeset.for_update(:update, %{status_code: 404}, tenant: tenant.id, actor: user)
      |> Ash.update!(tenant: tenant.id)

      [version | _] =
        TestVersion
        |> Ash.Query.filter(version_source_id == ^test.id)
        |> Ash.Query.sort(version_inserted_at: :desc)
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      {:ok, view, _html} = live(log_in_user(conn, user), "/tests/#{test.id}/history")
      Phoenix.PubSub.subscribe(Alternera.PubSub, "tests:#{tenant.id}")

      view
      |> element("button[phx-click='toggle_expand'][phx-value-version-id='#{version.id}']")
      |> render_click()

      view
      |> element("button[phx-click='restore_version'][phx-value-version-id='#{version.id}']")
      |> render_click()

      id = test.id
      page = view.pid
      assert_receive {:test_changed, _, ^id, %{origin: ^page}}, 2_000
    end
  end

  # A tenant's `disabled` is a super admin's switch. Replaying it from a
  # version let a tenant admin re-enable a tenant a super admin had disabled.
  describe "restoring a tenant version" do
    test "leaves the disabled flag alone and restores the rest", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      tenant
      |> Ash.Changeset.for_update(:update, %{name: "Before"}, actor: user)
      |> Ash.update!()

      [version | _] =
        Alternera.Accounts.Tenant.Version
        |> Ash.Query.filter(version_source_id == ^tenant.id)
        |> Ash.Query.sort(version_inserted_at: :desc)
        |> Ash.read!(authorize?: false)

      import Ecto.Query, only: [from: 2]

      {1, _} =
        Alternera.Repo.update_all(
          from(v in DataLayerInfo.table(Alternera.Accounts.Tenant.Version),
            where: v.id == ^Ecto.UUID.dump!(version.id)
          ),
          set: [changes: %{"name" => "Restored", "disabled" => true}]
        )

      {:ok, view, _html} =
        live(log_in_user(conn, user), "/tenants/#{tenant.id}?tenants_tab=history")

      view
      |> element("button[phx-click='toggle_expand'][phx-value-version-id='#{version.id}']")
      |> render_click()

      view
      |> element("button[phx-click='restore_version'][phx-value-version-id='#{version.id}']")
      |> render_click()

      restored = Ash.get!(Alternera.Accounts.Tenant, tenant.id, authorize?: false)
      assert restored.name == "Restored"
      refute restored.disabled
    end
  end

  describe "settings version history" do
    test "settings history tab renders on tenant page", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=history")

      html = render(view)
      assert html =~ "Settings History"
    end
  end
end
