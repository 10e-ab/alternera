defmodule AlterneraProxyWeb.UserShowDetailsAtomicityTest do
  @moduledoc """
  The User Details form on the admin user page spans two actions — `:update`
  for the profile and `:update_preferences` for the display settings — and
  they have to land or fail together.

  They used to run in sequence, unwrapped. A failure in the second one left
  the first already committed: the operator was told the save had failed
  while the name and email had in fact changed, and the error path leaves
  `@user` on the record as it was loaded, so the page went on showing the old
  values until a reload. That is worse than a lost edit now that this form can
  change the signed-in super admin's own login address.

  `timezone` carries `constraints max_length: 100`, which is the lever these
  tests pull: an over-long timezone is accepted by the form and refused by the
  second action, leaving the first one to be rolled back.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures, only: [enable_super_admin_bypass!: 0]

  alias AlterneraProxy.Accounts.User

  @edit_link "button[phx-click='edit_section'][phx-value-section='user_details']"
  @form "#edit-user-details-form"

  # Over the attribute's max_length: 100, so :update_preferences refuses it.
  @too_long_timezone String.duplicate("z", 101)

  setup %{conn: conn} do
    enable_super_admin_bypass!()
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    other = create_user(%{name: "Original", current_tenant_id: home.id})
    %{conn: log_in_user(conn, admin), admin: admin, other: other}
  end

  defp open_edit(conn, user) do
    {:ok, view, _html} = live(conn, "/users/#{user.id}")
    view |> element(@edit_link) |> render_click()
    view
  end

  defp reload(%User{id: id}), do: Ash.get!(User, id, authorize?: false)

  defp submit(view, params) do
    view |> element(@form) |> render_submit(%{"form" => params})
  end

  describe "when the second action fails" do
    test "the profile written by the first one is rolled back", %{conn: conn, other: other} do
      view = open_edit(conn, other)

      submit(view, %{
        "name" => "Renamed",
        "email" => "renamed@test.com",
        "timezone" => @too_long_timezone
      })

      reloaded = reload(other)

      assert reloaded.name == "Original"
      assert to_string(reloaded.email) == to_string(other.email)
    end

    test "a self-edit does not move your own login address", %{conn: conn, admin: admin} do
      view = open_edit(conn, admin)

      submit(view, %{
        "name" => "Renamed",
        "email" => "moved@test.com",
        "timezone" => @too_long_timezone
      })

      assert to_string(reload(admin).email) == to_string(admin.email)

      # The signed-in user must not be left pointing at an address that was
      # rolled back — the next page load would read the real record and
      # disagree with the navbar.
      assigns = :sys.get_state(view.pid).socket.assigns
      assert to_string(assigns.current_user.email) == to_string(admin.email)
    end

    test "the page keeps showing the record as it actually is", %{conn: conn, other: other} do
      view = open_edit(conn, other)

      html =
        submit(view, %{
          "name" => "Renamed",
          "email" => "renamed@test.com",
          "timezone" => @too_long_timezone
        })

      # Still in the form, with an error.
      assert has_element?(view, @form)
      assert html =~ "timezone"

      # The point is not which values the page shows but that they are the
      # TRUE ones. Before the rollback the page and the database disagreed:
      # the error path leaves `@user` on the record as it was loaded, while
      # the first action had already written the new name and email.
      assigns = :sys.get_state(view.pid).socket.assigns
      reloaded = reload(other)

      assert assigns.user.name == reloaded.name
      assert to_string(assigns.user.email) == to_string(reloaded.email)
      assert reloaded.name == "Original"
    end
  end

  describe "when both actions succeed" do
    test "the profile and the preferences are both written", %{conn: conn, other: other} do
      view = open_edit(conn, other)

      submit(view, %{
        "name" => "Renamed",
        "email" => "renamed@test.com",
        "timezone" => "Europe/Stockholm",
        "auto_pause_on_expand" => "true"
      })

      reloaded = reload(other)

      assert reloaded.name == "Renamed"
      assert to_string(reloaded.email) == "renamed@test.com"
      assert reloaded.timezone == "Europe/Stockholm"
      assert reloaded.auto_pause_on_expand == true
    end

    test "the page leaves edit mode and shows the new values", %{conn: conn, other: other} do
      view = open_edit(conn, other)

      html =
        submit(view, %{
          "name" => "Renamed",
          "email" => "renamed@test.com",
          "timezone" => "Europe/Stockholm"
        })

      refute has_element?(view, @form)
      assert html =~ "renamed@test.com"
    end
  end
end
