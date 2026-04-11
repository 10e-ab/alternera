defmodule ReactiveProxyWeb.VersionHistoryTest do
  @moduledoc """
  Tests for the VersionHistory LiveComponent rendered within the test editor.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Test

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

  describe "settings version history" do
    test "settings history tab renders on tenant page", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=history")

      html = render(view)
      assert html =~ "Settings History"
    end
  end
end
