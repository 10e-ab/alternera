defmodule ReactiveProxyWeb.VersionHistoryTest do
  @moduledoc """
  Tests for the VersionHistory LiveComponent rendered within the test editor.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  require Ash.Query

  alias AshPostgres.DataLayer.Info, as: DataLayerInfo
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.Test.Version, as: TestVersion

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

      {:ok, view, _html} = live(conn, "/tests/#{test.id}/edit")

      assert has_element?(view, "button", "History")
    end

    test "clicking history shows version timeline", %{conn: conn, user: user, tenant: tenant} do
      test = create_test(tenant, %{name: "History Timeline Test"})
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tests/#{test.id}/edit")

      # Click the history button
      html =
        view
        |> element("button", "History")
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

      {:ok, view, _html} = live(conn, "/tests/#{test.id}/edit")

      # Toggle history on
      view |> element("button", "History") |> render_click()

      html = render(view)
      assert html =~ "create"
      assert html =~ "fields"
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
      {:ok, view, _html} = live(conn, "/tests/#{test.id}/edit")

      view |> element("button", "History") |> render_click()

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
        ReactiveProxy.Repo.update_all(
          from(v in table, where: v.id == ^Ecto.UUID.dump!(version.id)),
          set: [changes: %{"enabled" => "not-a-boolean"}]
        )

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tests/#{test.id}/edit")
      view |> element("button", "History") |> render_click()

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
        ReactiveProxy.Accounts.Tenant.Version
        |> Ash.Query.filter(version_source_id == ^tenant.id)
        |> Ash.Query.sort(version_inserted_at: :desc)
        |> Ash.read!(authorize?: false)

      import Ecto.Query, only: [from: 2]

      {1, _} =
        ReactiveProxy.Repo.update_all(
          from(v in DataLayerInfo.table(ReactiveProxy.Accounts.Tenant.Version),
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

      restored = Ash.get!(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false)
      assert restored.name == "Restored"
      refute restored.disabled
    end
  end

  # A pipeline version recorded before spec 059 Q10 holds a wrapper's
  # expected values apart and reads Lua's `provided`: restored, they are
  # wrapper parameters read as `input` (`Pipelines.WrapperUpgrade`).
  describe "restoring a pipeline version from before wrapper parameters" do
    test "its expected values come back as wrapper parameters", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      alias ReactiveProxy.Pipelines.Pipeline

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Old wrapper #{System.unique_integer([:positive])}",
            host_pattern: "old-wrapper.example.com",
            parameters: [%{"name" => "region", "default" => "eu"}],
            implementation: [%{"id" => "next", "plugin" => "continue"}]
          },
          tenant: tenant.id,
          authorize?: false
        )
        |> Ash.create!(tenant: tenant.id)

      pipeline
      |> Ash.Changeset.for_update(:update, %{description: "touched"},
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.update!(tenant: tenant.id)

      [version | _] =
        Pipeline.Version
        |> Ash.Query.filter(version_source_id == ^pipeline.id)
        |> Ash.Query.sort(version_inserted_at: :desc)
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      import Ecto.Query, only: [from: 2]

      old_after = [
        %{
          "id" => "health-status",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => "return json.encode(provided.health)",
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "seen"}}]
          }
        }
      ]

      {1, _} =
        ReactiveProxy.Repo.update_all(
          from(v in DataLayerInfo.table(Pipeline.Version),
            where: v.id == ^Ecto.UUID.dump!(version.id)
          ),
          set: [
            changes: %{
              "expects" => [%{"name" => "health", "type" => "json", "required" => true}],
              "after" => old_after
            }
          ]
        )

      {:ok, view, _html} = live(log_in_user(conn, user), "/pipelines/#{pipeline.id}/edit")
      view |> element("button", "History") |> render_click()

      view
      |> element("button[phx-click='toggle_expand'][phx-value-version-id='#{version.id}']")
      |> render_click()

      view
      |> element("button[phx-click='restore_version'][phx-value-version-id='#{version.id}']")
      |> render_click()

      restored = Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)

      assert [
               %{"name" => "region", "kind" => "call"},
               %{"name" => "health", "kind" => "wrapper", "type" => "json"}
             ] = restored.parameters

      assert [%{"settings" => %{"source" => "return json.encode(input.health)"}}] =
               restored.after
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
