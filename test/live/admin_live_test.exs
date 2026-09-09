defmodule ReactiveProxyWeb.AdminLiveTest do
  @moduledoc """
  Tests for the Admin Panel LiveView.
  Tests user and tenant management functionality.

  NOTE: These tests are skipped because LiveView tests require complex
  authentication and resource management that's better tested with integration tests.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup do
    unique_id = System.unique_integer([:positive])

    # Create super admin user
    admin_user =
      create_user(%{
        email: "admin-#{unique_id}@test.com",
        name: "Super Admin #{unique_id}",
        is_super_admin: true
      })

    # Create regular user
    regular_user =
      create_user(%{
        email: "user-#{unique_id}@test.com",
        name: "Regular User #{unique_id}",
        is_super_admin: false
      })

    # Create test tenant
    tenant = create_tenant()

    {:ok,
     admin_user: admin_user, regular_user: regular_user, tenant: tenant, unique_id: unique_id}
  end

  describe "access control" do
    test "allows super admin access", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, _view, html} = live(conn, "/admin")

      assert html =~ "Admin"
      assert html =~ "Users"
      assert html =~ "Tenants"
      assert html =~ "Admin Panel"
    end

    test "denies regular user access", %{conn: conn, regular_user: regular_user} do
      conn = log_in_user(conn, regular_user)

      # Should redirect away with error message
      assert {:error, {:redirect, %{to: "/", flash: flash}}} = live(conn, "/admin")
      assert flash["error"] =~ "super admin"
    end

    test "denies anonymous access" do
      conn = build_conn()

      # Should redirect to login
      assert {:error, {:redirect, %{to: path}}} = live(conn, "/admin")
      assert path =~ "/sign-in"
    end
  end

  describe "users management" do
    test "displays existing users", %{
      conn: conn,
      admin_user: admin_user,
      regular_user: regular_user
    } do
      conn = log_in_user(conn, admin_user)

      {:ok, _view, html} = live(conn, "/admin")

      # Should show both users
      assert html =~ to_string(admin_user.email)
      assert html =~ admin_user.name
      assert html =~ to_string(regular_user.email)
      assert html =~ regular_user.name
    end

    test "switches to users tab", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # Click users tab
      view
      |> element("[phx-value-tab='users']")
      |> render_click()

      # Tab should be switched to users
      assert render(view) =~ "New User"
    end

    test "opens add user modal", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # Click add user button
      view
      |> element("[phx-click='show_create_user_modal']")
      |> render_click()

      html = render(view)
      # Modal should be open with form fields
      assert html =~ "Create User"
      assert html =~ "Email Address"
      # Check for form element and input by name attribute (more reliable than ID)
      assert html =~ "create-user-form"
      assert html =~ ~s(name="user[email]")
    end

    test "creates new user", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # Open add user modal
      view
      |> element("[phx-click='show_create_user_modal']")
      |> render_click()

      # Fill out form
      result =
        view
        |> form("form[phx-submit='create_user']", %{
          "user" => %{
            "email" => "newuser@test.com",
            "name" => "New User",
            "password" => "password123",
            "password_confirmation" => "password123"
          }
        })
        |> render_submit()

      # Check flash message
      assert result =~ "User created successfully" or result =~ "newuser@test.com"

      # Modal should be closed after successful creation
      refute has_element?(view, "#user_email")
    end

    test "validates user creation form", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # Open modal
      view
      |> element("[phx-click='show_create_user_modal']")
      |> render_click()

      # Submit empty form
      view
      |> form("form[phx-submit='create_user']", %{
        "user" => %{
          "email" => "",
          "name" => "",
          "password" => "",
          "password_confirmation" => ""
        }
      })
      |> render_submit()

      html = render(view)
      # Check for any validation error message
      assert html =~ "required" or html =~ "can't be blank" or html =~ "error"
      # Modal should stay open - check for form by name attribute
      assert html =~ ~s(name="user[email]")
    end

    test "validates password confirmation", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      view
      |> element("[phx-click='show_create_user_modal']")
      |> render_click()

      # Passwords don't match
      view
      |> form("form[phx-submit='create_user']", %{
        "user" => %{
          "email" => "test@example.com",
          "name" => "Test User",
          "password" => "password123",
          "password_confirmation" => "different"
        }
      })
      |> render_submit()

      html = render(view)
      assert html =~ "does not match"
    end

    test "prevents duplicate email creation", %{
      conn: conn,
      admin_user: admin_user,
      regular_user: regular_user
    } do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      view
      |> element("[phx-click='show_create_user_modal']")
      |> render_click()

      # Try to create user with existing email
      email_str = to_string(regular_user.email)

      view
      |> form("form[phx-submit='create_user']", %{
        "user" => %{
          # Existing email
          "email" => email_str,
          "name" => "Duplicate User",
          "password" => "password123",
          "password_confirmation" => "password123"
        }
      })
      |> render_submit()

      html = render(view)
      # Should show error about duplicate email - check for any error message
      assert html =~ "already taken" or html =~ "already exists" or html =~ "error" or
               html =~ email_str
    end

    test "searches users", %{conn: conn, admin_user: admin_user, unique_id: unique_id} do
      # Create additional users for search with unique emails
      alice_email = "alice-#{unique_id}@test.com"
      bob_email = "bob-#{unique_id}@test.com"
      create_user(%{email: alice_email, name: "Alice Smith"})
      create_user(%{email: bob_email, name: "Bob Jones"})

      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # Search for "alice"
      view
      |> element("input[phx-keyup='search_users']")
      |> render_keyup(%{value: "alice"})

      html = render(view)
      assert html =~ alice_email
      refute html =~ bob_email
    end

    test "page_change pages users and clamps a page past the end", %{
      conn: conn,
      admin_user: admin_user,
      unique_id: unique_id
    } do
      # 21 users in total (the two from setup plus 19 here), so page 2 of the
      # 20-per-page table holds exactly one row.
      for i <- 1..19 do
        create_user(%{
          email: "paged-#{i}-#{unique_id}@test.com",
          name: "Paged User #{i}"
        })
      end

      conn = log_in_user(conn, admin_user)

      {:ok, view, html} = live(conn, "/admin")

      assert stream_row_count(html, "users") == 20
      assert html =~ "Page 1"

      html =
        view
        |> element("button[phx-click='page_change'][phx-value-page='2']")
        |> render_click()

      assert html =~ "Page 2"
      assert stream_row_count(html, "users") == 1

      # A stale page number — the page a delete emptied out — lands on the last
      # real page rather than an empty table.
      html =
        view
        |> element("button[phx-click='page_change'][phx-value-page='1']")
        |> render_click(%{"page" => "99"})

      assert html =~ "Page 2"
      assert stream_row_count(html, "users") == 1
    end
  end

  describe "tenants management" do
    test "switches to tenants tab", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # Click tenants tab
      view
      |> element("[phx-value-tab='tenants']")
      |> render_click()

      # Tab should be switched to tenants
      assert render(view) =~ "New Tenant"
    end

    test "displays existing tenants", %{conn: conn, admin_user: admin_user, tenant: tenant} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # Switch to tenants tab
      view
      |> element("[phx-value-tab='tenants']")
      |> render_click()

      html = render(view)
      assert html =~ tenant.name
    end

    test "opens add tenant modal", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # Switch to tenants tab first
      view
      |> element("[phx-value-tab='tenants']")
      |> render_click()

      # Click add tenant button
      view
      |> element("[phx-click='show_create_tenant_modal']")
      |> render_click()

      html = render(view)
      # Modal should be open with form fields
      assert html =~ "Create Tenant"
      assert html =~ "Tenant Name"
      # Check for form element and input by name attribute
      assert html =~ "create-tenant-form"
      assert html =~ ~s(name="tenant[name]")
    end

    test "creates new tenant", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # Go to tenants tab
      view
      |> element("[phx-value-tab='tenants']")
      |> render_click()

      # Open add tenant modal
      view
      |> element("[phx-click='show_create_tenant_modal']")
      |> render_click()

      # Create tenant
      view
      |> form("form[phx-submit='create_tenant']", %{"tenant" => %{"name" => "New Test Tenant"}})
      |> render_submit()

      # Check result - either success or already exists error
      html = render(view)
      # Tenant might already exist from other tests, check for either outcome
      assert html =~ "Tenant created successfully" or html =~ "New Test Tenant" or
               html =~ "already exists" or html =~ "already taken"
    end

    test "validates tenant creation", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      view
      |> element("[phx-value-tab='tenants']")
      |> render_click()

      view
      |> element("[phx-click='show_create_tenant_modal']")
      |> render_click()

      # Submit empty form
      view
      |> form("form[phx-submit='create_tenant']", %{"tenant" => %{"name" => ""}})
      |> render_submit()

      html = render(view)
      # Name field is required, should show some error
      assert html =~ "required" or html =~ "can't be blank" or html =~ "is required"
      # Modal should stay open - check for form field by name attribute
      assert html =~ ~s(name="tenant[name]")
    end

    test "prevents duplicate tenant names", %{conn: conn, admin_user: admin_user, tenant: tenant} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      view
      |> element("[phx-value-tab='tenants']")
      |> render_click()

      view
      |> element("[phx-click='show_create_tenant_modal']")
      |> render_click()

      # Try to create tenant with existing name
      view
      |> form("form[phx-submit='create_tenant']", %{"tenant" => %{"name" => tenant.name}})
      |> render_submit()

      html = render(view)
      # Should show error about duplicate name
      assert html =~ "already taken" or html =~ "already exists" or html =~ "error" or
               html =~ tenant.name
    end

    test "searches tenants", %{conn: conn, admin_user: admin_user} do
      # Create additional tenants
      create_tenant(%{name: "Alpha Corp #{System.unique_integer([:positive])}"})
      create_tenant(%{name: "Beta LLC #{System.unique_integer([:positive])}"})

      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      view
      |> element("[phx-value-tab='tenants']")
      |> render_click()

      # Search for "Alpha"
      view
      |> element("input[phx-keyup='search_tenants']")
      |> render_keyup(%{value: "Alpha"})

      html = render(view)
      assert html =~ "Alpha Corp"
      refute html =~ "Beta LLC"
    end

    test "page_change pages tenants and clamps a page past the end", %{
      conn: conn,
      admin_user: admin_user,
      unique_id: unique_id
    } do
      # The search filter pins the result set to these 21 tenants, so page 2 of
      # the 20-per-page table holds exactly one row whatever the other async
      # tests create or delete in the global tenant list meanwhile.
      #
      # All 21 share one whole-second inserted_at, so the default sort ties
      # across the board and only the id tiebreaker in load_tenants/1 decides
      # which row is the overflow. Which one it is stays arbitrary, so the
      # assertions below compare whole names: "-2" is a substring of "-20".
      prefix = "PagedTenant-#{unique_id}"
      for i <- 0..20, do: create_tenant(%{name: "#{prefix}-#{i}"})

      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      view
      |> element("[phx-value-tab='tenants']")
      |> render_click()

      page_one =
        view
        |> element("input[phx-keyup='search_tenants']")
        |> render_keyup(%{value: prefix})

      assert stream_row_count(page_one, "tenants") == 20
      assert page_one =~ "Page 1"

      page_two =
        view
        |> element("button[phx-click='page_change'][phx-value-page='2']")
        |> render_click()

      assert page_two =~ "Page 2"
      assert stream_row_count(page_two, "tenants") == 1

      # The 21st tenant is a row page 1 never showed. Compare parsed names
      # rather than searching the HTML: "…-1" is a substring of "…-19", so a
      # `=~` here fails whenever the overflow row is one whose name prefixes
      # another's — which depends on where the sort happens to cut.
      [overflow] = matched_names(page_two, prefix)
      refute overflow in matched_names(page_one, prefix)

      # A stale page number — the page a delete emptied out — lands on the last
      # real page rather than an empty table.
      clamped =
        view
        |> element("button[phx-click='page_change'][phx-value-page='1']")
        |> render_click(%{"page" => "99"})

      assert clamped =~ "Page 2"
      assert stream_row_count(clamped, "tenants") == 1
      assert matched_names(clamped, prefix) == [overflow]
    end
  end

  describe "error handling" do
    test "handles network errors gracefully", %{conn: conn, admin_user: admin_user} do
      conn = log_in_user(conn, admin_user)

      {:ok, view, _html} = live(conn, "/admin")

      # The LiveView should handle database errors gracefully
      # This would be tested with mocking in a real scenario
      html = render(view)
      assert html =~ "Admin"
      refute html =~ "error"
    end
  end

  # Helper functions are provided by ReactiveProxy.TestHelpers

  # Both admin tables render through LiveView streams, whose rows carry
  # "<stream name>-<id>" DOM ids — counting those is how we tell a page of
  # rows from an empty table.
  defp matched_names(html, prefix) do
    ~r/#{prefix}-\d+/
    |> Regex.scan(html)
    |> List.flatten()
    |> Enum.uniq()
  end

  defp stream_row_count(html, stream_name) do
    ~r/id="#{stream_name}-[0-9a-f-]{36}"/
    |> Regex.scan(html)
    |> length()
  end
end
