defmodule AlterneraWeb.Features.AdminUsersTest do
  @moduledoc """
  The Admin Panel's Users tab, driven through its search box, table headers
  and pagination the way a user does it, with the rows and URL read back.

  The user list is installation-wide, so every fixture email carries a
  per-test prefix and the search pins the rows to this test's users. Where
  the order is the default one (newest first, id as the tiebreaker) the
  expected ids are read back from the database in that order.
  """

  use AlterneraWeb.FeatureCase, async: true

  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.User

  @form "#users-filter-form"
  @table "#admin-users-table"
  @by_email %{"user_sort_by" => "email", "user_sort_dir" => "asc"}
  # Tenants is the panel's default tab, so every URL here names this one.
  @users_tab %{"admin_tab" => "users"}

  setup %{conn: conn} do
    uid = System.unique_integer([:positive])
    admin = create_user(%{email: "users-admin-#{uid}@test.com", is_super_admin: true})
    prefix = "fu#{uid}"

    users = %{
      charlie: create_user(%{email: "#{prefix}-charlie@test.com"}),
      alpha: create_user(%{email: "#{prefix}-alpha@test.com"}),
      bravo: create_user(%{email: "#{prefix}-bravo@test.com"}),
      other: create_user(%{email: "zz-other-#{uid}@test.com"})
    }

    {:ok, conn: log_in_user(conn, admin), admin: admin, prefix: prefix, users: users}
  end

  describe "toolbar" do
    test "search, Clear, the count and help stand on one line", %{conn: conn, prefix: prefix} do
      row = "#admin-users .alternera-toolbar-row"

      conn
      |> visit(page(%{}))
      |> assert_has(row, count: 1)
      |> assert_has("#{row} #{@form} input[name=user_search][phx-debounce='300']")
      |> assert_has("#{row} #{@form} button[phx-click=clear_user_filters][disabled]")
      |> assert_has("#{row} > a[data-help-topic=admin_users]", count: 1)
      # The tab has no reload event, so no button for one.
      |> refute_has("#{row} button[aria-label=Refresh]")
      |> refute_has("#{@form}-card")
      |> within(@form, &fill_in(&1, "Search Users", with: prefix))
      |> assert_has("#{row} > span", text: "Showing 3 of 3 users")
      |> assert_has("#{@form} button[phx-click=clear_user_filters]:not([disabled])")
    end
  end

  describe "search" do
    test "typing into the box narrows the rows and writes the URL", %{
      conn: conn,
      prefix: prefix,
      users: u
    } do
      session =
        conn
        |> visit(page(%{}))
        |> within(@form, &fill_in(&1, "Search Users", with: prefix))

      assert rows(session) == default_order(u, [:alpha, :bravo, :charlie])
      assert_url(session, "/admin", query_params: tab(%{"user" => prefix}))
    end

    test "a deep link shows the same rows and fills the box in", %{
      conn: conn,
      prefix: prefix,
      users: u
    } do
      extra = create_pages(prefix)

      session = visit(conn, page(Map.merge(@by_email, %{"user" => prefix, "user_page" => "2"})))

      # 24 matches by email: alpha, bravo, charlie, page-01..21. Page 2 holds
      # the last four.
      assert rows(session) == Enum.map(Enum.take(extra, -4), & &1.id)
      refute u.alpha.id in rows(session)

      session
      |> assert_has(~s(#{@form} input[name="user_search"][value="#{prefix}"]))
      |> assert_has("span", text: "Page 2")
    end

    test "Clear brings every row back and drops the params", %{
      conn: conn,
      admin: admin,
      prefix: prefix,
      users: u
    } do
      session =
        conn
        |> visit(page(%{"user" => prefix}))
        |> click_button(~s([aria-label="Clear Filters"]), "Clear")

      assert rows(session) == first_page(admin)
      assert u.other.id in rows(session)
      assert_url(session, "/admin", query_params: tab(%{}))
      assert_has(session, ~s(#{@form} input[name="user_search"][value=""]))
    end
  end

  describe "sorting" do
    test "a header click sorts, and the sort outlives a search change and a reload", %{
      conn: conn,
      prefix: prefix,
      users: u
    } do
      session =
        conn
        |> visit(page(%{"user" => prefix}))
        |> click_button("[data-col-id=user]", "User")

      assert rows(session) == ids(u, [:alpha, :bravo, :charlie])

      sorted = Map.put(@by_email, "user", prefix)
      assert_url(session, "/admin", query_params: tab(sorted))

      session = within(session, @form, &fill_in(&1, "Search Users", with: "#{prefix}-b"))
      assert rows(session) == ids(u, [:bravo])

      searched = Map.put(sorted, "user", "#{prefix}-b")
      assert_url(session, "/admin", query_params: tab(searched))

      reloaded = visit(conn, page(Map.put(sorted, "user", prefix)))
      assert rows(reloaded) == ids(u, [:alpha, :bravo, :charlie])
    end

    test "a second click reverses the order", %{conn: conn, prefix: prefix, users: u} do
      session =
        conn
        |> visit(page(%{"user" => prefix}))
        |> click_button("[data-col-id=user]", "User")
        |> click_button("[data-col-id=user]", "User")

      assert rows(session) == ids(u, [:charlie, :bravo, :alpha])

      assert_url(session, "/admin",
        query_params:
          tab(%{"user" => prefix, "user_sort_by" => "email", "user_sort_dir" => "desc"})
      )
    end
  end

  describe "pagination" do
    test "page 2 keeps the search, survives a reload, and a search change drops it", %{
      conn: conn,
      prefix: prefix
    } do
      extra = create_pages(prefix)
      search = "#{prefix}-page"

      session =
        conn
        |> visit(page(%{}))
        |> within(@form, &fill_in(&1, "Search Users", with: search))
        |> click_button("Next")

      on_page_2 = extra |> default_order() |> Enum.drop(20)
      assert length(on_page_2) == 1
      assert rows(session) == on_page_2

      searched = %{"user" => search}
      paged = Map.put(searched, "user_page", "2")

      session
      |> assert_has(~s(#{@form} input[name="user_search"][value="#{search}"]))
      |> assert_url("/admin", query_params: tab(paged))

      reloaded = visit(conn, page(paged))
      assert rows(reloaded) == on_page_2
      assert_has(reloaded, "span", text: "Page 2")

      # Back to page 1 is the default, so the page leaves the URL.
      back = click_button(reloaded, "Previous")
      assert rows(back) == extra |> default_order() |> Enum.take(20)
      assert_url(back, "/admin", query_params: tab(searched))

      # A new search starts from the top again.
      session = within(session, @form, &fill_in(&1, "Search Users", with: "#{search}-2"))
      assert_url(session, "/admin", query_params: tab(%{"user" => "#{search}-2"}))
      assert rows(session) == extra |> Enum.take(-2) |> default_order()
    end

    test "a sort change drops the page", %{conn: conn, prefix: prefix} do
      create_pages(prefix)

      conn
      |> visit(page(%{"user" => prefix, "user_page" => "2"}))
      |> click_button("[data-col-id=user]", "User")
      |> assert_url("/admin", query_params: tab(Map.put(@by_email, "user", prefix)))
      |> assert_has("span", text: "Page 1")
    end

    test "a page past the end shows the last page", %{conn: conn, prefix: prefix} do
      extra = create_pages(prefix)

      session = visit(conn, page(Map.merge(@by_email, %{"user" => prefix, "user_page" => "9"})))

      assert rows(session) == Enum.map(Enum.take(extra, -4), & &1.id)
      assert_has(session, "span", text: "Page 2")
    end
  end

  defp page(params), do: "/admin?" <> URI.encode_query(tab(params))

  defp tab(params), do: Map.merge(@users_tab, params)

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(users, keys), do: Enum.map(keys, &Map.fetch!(users, &1).id)

  # Twenty-one more matches for `prefix`, named so they sort after the three
  # from setup and in creation order.
  defp create_pages(prefix) do
    for n <- 1..21 do
      create_user(%{email: "#{prefix}-page-#{String.pad_leading("#{n}", 2, "0")}@test.com"})
    end
  end

  defp default_order(users, keys), do: default_order(Enum.map(keys, &Map.fetch!(users, &1)))

  defp default_order(records) do
    ids = Enum.map(records, & &1.id)

    User
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.sort(inserted_at: :desc, id: :asc)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.id)
  end

  # The unfiltered first page as the super admin sees it.
  defp first_page(admin) do
    User
    |> Ash.Query.sort(inserted_at: :desc, id: :asc)
    |> Ash.Query.limit(20)
    |> Ash.read!(actor: admin)
    |> Enum.map(& &1.id)
  end
end
