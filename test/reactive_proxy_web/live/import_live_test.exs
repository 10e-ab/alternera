defmodule ReactiveProxyWeb.ImportLiveTest do
  @moduledoc """
  Tests for the Import wizard LiveView.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "import-live-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  describe "mount" do
    test "anonymous visit redirects to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: path}}} = live(conn, "/import")
      assert path =~ "/sign-in"
    end

    test "import page mounts at /import", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/import")

      assert html =~ "Import"
      assert html =~ "Upload"
    end

    test "shows upload step initially", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/import")

      assert html =~ "Upload YAML or ZIP file"
      assert html =~ "Validate &amp; Preview"
    end

    test "shows step indicator", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/import")

      assert html =~ "1. Upload"
      assert html =~ "2. Preview"
      assert html =~ "3. Results"
    end
  end

  describe "file upload" do
    test "upload form is present", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/import")

      assert has_element?(view, "#import-upload-form")
      assert has_element?(view, "button", "Validate & Preview")
    end
  end
end
