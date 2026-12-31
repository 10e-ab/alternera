defmodule AlterneraWeb.Features.AdminTenantsTest do
  @moduledoc """
  The Admin Panel's Tenants tab, driven through its search box, table headers
  and pagination the way a user does it, with the rows and URL read back.

  The tenant list is installation-wide, so every fixture name carries a
  per-test prefix and the search pins the rows to this test's tenants. Where
  the order is the default one (newest first, id as the tiebreaker) the
  expected ids are read back from the database in that order: tenants created
  in the same second tie on `inserted_at`, and the ids are random.
  """

  use AlterneraWeb.FeatureCase, async: true

  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.Tenant

  @form "#tenants-filter-form"
  @table "#admin-tenants-table"
  @base_params %{"admin_tab" => "tenants"}
  @by_name %{"tenant_sort_by" => "name", "tenant_sort_dir" => "asc"}

  setup %{conn: conn} do
    uid = System.unique_integer([:positive])
    admin = create_user(%{email: "tenants-admin-#{uid}@test.com", is_super_admin: true})
    prefix = "Ft#{uid}"

    tenants = %{
      charlie: create_tenant(%{name: "#{prefix} Charlie"}),
      alpha: create_tenant(%{name: "#{prefix} Alpha"}),
      bravo: create_tenant(%{name: "#{prefix} Bravo"}),
      other: create_tenant(%{name: "Zz other #{uid}"})
    }

    {:ok, conn: log_in_user(conn, admin), prefix: prefix, tenants: tenants}
  end

  describe "toolbar" do
    test "search, Clear, the count and help stand on one line", %{conn: conn, prefix: prefix} do
      row = "#admin-tenants .alternera-toolbar-row"

      conn
      |> visit(page())
      |> assert_has(row, count: 1)
      |> assert_has("#{row} #{@form} input[name=tenant_search][phx-debounce='300']")
      |> assert_has("#{row} #{@form} button[phx-click=clear_tenant_filters][disabled]")
      |> assert_has("#{row} > a[data-help-topic=admin_tenants]", count: 1)
      # The tab has no reload event, so no button for one.
      |> refute_has("#{row} button[aria-label=Refresh]")
      |> refute_has("#{@form}-card")
      |> within(@form, &fill_in(&1, "Search Tenants", with: prefix))
      |> assert_has("#{row} > span", text: "Showing 3 of 3 tenants")
      |> assert_has("#{@form} button[phx-click=clear_tenant_filters]:not([disabled])")
    end
  end

  describe "search" do
    # The search box sits in a form whose change event is `search_tenants`,
    # and a form change carries the field by its name, `tenant_search`. The
    # handler used to accept only the `value` a keyup sends, so typing into
    # the box crashed the tab.
    test "typing into the box narrows the rows and writes the URL", %{
      conn: conn,
      prefix: prefix,
      tenants: t
    } do
      session =
        conn
        |> visit(page())
        |> within(@form, &fill_in(&1, "Search Tenants", with: prefix))

      assert rows(session) == default_order(t, [:alpha, :bravo, :charlie])
      assert_url(session, "/admin", query_params: Map.put(@base_params, "tenant", prefix))
    end

    test "a deep link shows the same rows and fills the box in", %{
      conn: conn,
      prefix: prefix,
      tenants: t
    } do
      extra = create_pages(prefix)

      session =
        visit(conn, page(Map.merge(@by_name, %{"tenant" => prefix, "tenant_page" => "2"})))

      # 24 matches by name: Alpha, Bravo, Charlie, Page 01..21. Page 2 holds
      # the last four.
      assert rows(session) == Enum.map(Enum.take(extra, -4), & &1.id)
      refute t.alpha.id in rows(session)

      session
      |> assert_has(~s(#{@form} input[name="tenant_search"][value="#{prefix}"]))
      |> assert_has("span", text: "Page 2")
    end

    test "Clear brings every row back and drops the params", %{
      conn: conn,
      prefix: prefix,
      tenants: t
    } do
      session =
        conn
        |> visit(page(%{"tenant" => prefix}))
        |> click_button(~s([aria-label="Clear Filters"]), "Clear")

      assert rows(session) == first_page()
      assert t.other.id in rows(session)
      assert_url(session, "/admin", query_params: @base_params)
      assert_has(session, ~s(#{@form} input[name="tenant_search"][value=""]))
    end
  end

  describe "sorting" do
    test "a header click sorts, and the sort outlives a search change and a reload", %{
      conn: conn,
      prefix: prefix,
      tenants: t
    } do
      session =
        conn
        |> visit(page(%{"tenant" => prefix}))
        |> click_button("[data-col-id=tenant]", "Tenant")

      assert rows(session) == ids(t, [:alpha, :bravo, :charlie])

      sorted = @base_params |> Map.merge(@by_name) |> Map.put("tenant", prefix)
      assert_url(session, "/admin", query_params: sorted)

      session = within(session, @form, &fill_in(&1, "Search Tenants", with: "#{prefix} B"))
      assert rows(session) == ids(t, [:bravo])

      searched = Map.put(sorted, "tenant", "#{prefix} B")
      assert_url(session, "/admin", query_params: searched)

      reloaded = visit(conn, page(Map.put(sorted, "tenant", prefix)))
      assert rows(reloaded) == ids(t, [:alpha, :bravo, :charlie])
    end

    test "a second click reverses the order", %{conn: conn, prefix: prefix, tenants: t} do
      session =
        conn
        |> visit(page(%{"tenant" => prefix}))
        |> click_button("[data-col-id=tenant]", "Tenant")
        |> click_button("[data-col-id=tenant]", "Tenant")

      assert rows(session) == ids(t, [:charlie, :bravo, :alpha])

      assert_url(session, "/admin",
        query_params:
          Map.merge(@base_params, %{
            "tenant" => prefix,
            "tenant_sort_by" => "name",
            "tenant_sort_dir" => "desc"
          })
      )
    end
  end

  describe "pagination" do
    test "page 2 keeps the search, survives a reload, and a search change drops it", %{
      conn: conn,
      prefix: prefix
    } do
      extra = create_pages(prefix)
      search = "#{prefix} Page"

      session =
        conn
        |> visit(page())
        |> within(@form, &fill_in(&1, "Search Tenants", with: search))
        |> click_button("Next")

      on_page_2 = extra |> default_order() |> Enum.drop(20)
      assert length(on_page_2) == 1
      assert rows(session) == on_page_2

      searched = Map.put(@base_params, "tenant", search)
      paged = Map.put(searched, "tenant_page", "2")

      session
      |> assert_has(~s(#{@form} input[name="tenant_search"][value="#{search}"]))
      |> assert_url("/admin", query_params: paged)

      reloaded = visit(conn, page(paged))
      assert rows(reloaded) == on_page_2
      assert_has(reloaded, "span", text: "Page 2")

      # Back to page 1 is the default, so the page leaves the URL.
      back = click_button(reloaded, "Previous")
      assert rows(back) == extra |> default_order() |> Enum.take(20)
      assert_url(back, "/admin", query_params: searched)

      # A new search starts from the top again.
      session = within(session, @form, &fill_in(&1, "Search Tenants", with: "#{search} 2"))
      assert_url(session, "/admin", query_params: Map.put(@base_params, "tenant", "#{search} 2"))
      assert rows(session) == extra |> Enum.take(-2) |> default_order()
    end

    test "a sort change drops the page", %{conn: conn, prefix: prefix} do
      create_pages(prefix)

      conn
      |> visit(page(%{"tenant" => prefix, "tenant_page" => "2"}))
      |> click_button("[data-col-id=tenant]", "Tenant")
      |> assert_url("/admin",
        query_params: @base_params |> Map.merge(@by_name) |> Map.put("tenant", prefix)
      )
      |> assert_has("span", text: "Page 1")
    end

    test "a page past the end shows the last page", %{conn: conn, prefix: prefix} do
      extra = create_pages(prefix)

      session =
        visit(conn, page(Map.merge(@by_name, %{"tenant" => prefix, "tenant_page" => "9"})))

      assert rows(session) == Enum.map(Enum.take(extra, -4), & &1.id)
      assert_has(session, "span", text: "Page 2")
    end
  end

  defp page(params \\ %{}), do: "/admin?" <> URI.encode_query(Map.merge(@base_params, params))

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(tenants, keys), do: Enum.map(keys, &Map.fetch!(tenants, &1).id)

  # Twenty-one more matches for `prefix`, named so they sort after the three
  # from setup and in creation order.
  defp create_pages(prefix) do
    for n <- 1..21 do
      create_tenant(%{name: "#{prefix} Page #{String.pad_leading("#{n}", 2, "0")}"})
    end
  end

  defp default_order(tenants, keys), do: default_order(Enum.map(keys, &Map.fetch!(tenants, &1)))

  defp default_order(records) do
    ids = Enum.map(records, & &1.id)

    Tenant
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.sort(inserted_at: :desc, id: :asc)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.id)
  end

  defp first_page do
    Tenant
    |> Ash.Query.sort(inserted_at: :desc, id: :asc)
    |> Ash.Query.limit(20)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.id)
  end
end
