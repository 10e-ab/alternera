defmodule ReactiveProxyWeb.TestsLiveMountTest do
  @moduledoc """
  Regression tests for TestsLive mount and basic operations.

  Verifies that the page mounts without crashing and that basic operations
  (creating, editing) don't cause errors. This catches regressions where
  assigns like current_page, per_page, sort_field, sort_direction are not
  initialized before load_tests/1 is called.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Test

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    user =
      create_user(%{
        email: "tests-live-#{unique_id}@test.com",
        name: "Tests Live User #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  defp create_test(tenant, attrs \\ %{}) do
    default_attrs = %{
      name: "Test #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      tenant_id: tenant.id,
      conditions: %{},
      response_headers: %{},
      response_text_body: "test response"
    }

    attrs = Map.merge(default_attrs, attrs)

    Test
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "mount" do
    test "page mounts with mocks tab by default", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tests")

      assert html =~ "Mocks &amp; Spies"
    end

    test "page mounts with explicit tab parameter", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tests?tests_tab=spies")

      assert html =~ "Spies"
    end
  end

  describe "create test" do
    test "navigating to new test page does not crash", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tests/new")

      # The editor should be shown
      assert html =~ "New Mock" or html =~ "test-editor-modal"
    end

    test "navigating to new spy page does not crash", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tests/new?type=spy")

      assert html =~ "New Spy" or html =~ "test-editor-modal"
    end
  end

  describe "edit test" do
    test "navigating to edit page for existing test does not crash", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      test_record = create_test(tenant)
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tests/#{test_record.id}/edit")

      # The editor should be shown with the test data
      assert html =~ "Edit Test" or html =~ "test-editor-modal"
    end

    test "saving an edited test does not crash", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      test_record = create_test(tenant)
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tests/#{test_record.id}/edit")

      # Submit save with updated data
      render_hook(view, "save_test", %{
        "test" => %{
          "name" => test_record.name,
          "type" => "mock",
          "enabled" => "true",
          "priority" => "100",
          "status_code" => "200",
          "conditions" => %{},
          "response_headers" => %{},
          "response_text_body" => "updated response"
        }
      })

      # After save, should redirect back without crashing
      {_path, _flash} = assert_redirect(view)
    end
  end

  describe "search and filter" do
    test "search event does not crash", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tests")

      # Trigger search - this calls load_tests which needs current_page etc.
      html = render_hook(view, "search", %{})

      # Page should still be rendered
      assert html =~ "Mocks &amp; Spies"
    end

    test "clear_filters event does not crash", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tests?tests_name=test&tests_enabled=true")

      # Clear filters
      render_hook(view, "clear_filters", %{})

      # Should patch URL to remove filters
      assert_patch(view, "/tests?tests_tab=mocks_spies")
    end
  end
end
