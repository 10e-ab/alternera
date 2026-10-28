defmodule AlterneraProxyWeb.Features.TestsListFiltersTest do
  @moduledoc """
  The Mocks & Spies list, driven through its filter panel and table headers
  the way a user does it: fields found by their labels, headers clicked by
  their text, and the rows and URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test
  alias AlterneraProxyWeb.Live.Shared.ExpansionIds

  @page "/tests?tests_view=table"
  @form "#tests-filter-form-mock-spy"
  @table "#tests-list-mock-spy"
  @base_params %{"tests_tab" => "mocks_spies", "tests_view" => "table"}

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})

    tests = %{
      orders:
        create_test(tenant, "B orders mock", :mock,
          priority: 10,
          labels: %{"env" => "prod", "team" => "shop"}
        ),
      billing:
        create_test(tenant, "C billing mock", :mock, priority: 100, labels: %{"env" => "prod"}),
      orders_spy:
        create_test(tenant, "A orders spy", :spy, priority: 200, labels: %{"env" => "staging"}),
      disabled: create_test(tenant, "D orders disabled", :mock, priority: 20, enabled: false)
    }

    {:ok, conn: log_in_user(conn, user), tenant: tenant, tests: tests}
  end

  describe "filter panel" do
    test "each field narrows the rows and is written to the URL", %{conn: conn, tests: t} do
      session = visit(conn, @page)
      assert rows(session) == ids(t, [:orders, :disabled, :billing, :orders_spy])

      session = within(session, @form, &fill_in(&1, "Search", with: "orders"))
      assert rows(session) == ids(t, [:orders, :disabled, :orders_spy])
      assert_url(session, "/tests", query_params: Map.put(@base_params, "tests_name", "orders"))

      session = within(session, @form, &select(&1, "Status", option: "Enabled"))
      assert rows(session) == ids(t, [:orders, :orders_spy])

      session = within(session, @form, &select(&1, "Priority", option: "High (1-50)"))
      assert rows(session) == ids(t, [:orders])

      session = within(session, @form, &select(&1, "Priority", option: "All"))
      session = within(session, @form, &select(&1, "Type", option: "Spies"))
      assert rows(session) == ids(t, [:orders_spy])

      assert_url(session, "/tests",
        query_params:
          Map.merge(@base_params, %{
            "tests_name" => "orders",
            "tests_enabled" => "enabled",
            "tests_type" => "spy"
          })
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{conn: conn, tests: t} do
      session =
        visit(conn, @page <> "&tests_name=orders&tests_enabled=enabled&tests_priority=high")

      assert rows(session) == ids(t, [:orders])

      session
      |> assert_has(~s(#{@form} input[name="filters[name]"][value="orders"]))
      |> assert_has(~s(#{@form} select[name="filters[enabled]"] option[selected]),
        text: "Enabled"
      )
      |> assert_has(~s(#{@form} select[name="filters[priority]"] option[selected]),
        text: "High (1-50)"
      )
    end

    test "Clear brings every row back and drops the params", %{conn: conn, tests: t} do
      session =
        conn
        |> visit(@page <> "&tests_name=orders&tests_enabled=disabled")
        |> click_button(~s([aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(t, [:orders, :disabled, :billing, :orders_spy])
      assert_url(session, "/tests", query_params: @base_params)

      assert_has(session, ~s(#{@form} input[name="filters[name]"][value=""]))
    end
  end

  describe "sorting" do
    test "a header click sorts, and the sort outlives a filter change and a reload", %{
      conn: conn,
      tests: t
    } do
      session = conn |> visit(@page) |> click_button("Name / Description")
      assert rows(session) == ids(t, [:orders_spy, :orders, :billing, :disabled])

      sorted = Map.merge(@base_params, %{"tests_sort" => "name", "tests_sort_dir" => "asc"})
      assert_url(session, "/tests", query_params: sorted)

      # Any later patch rebuilds the URL; the sort has to be part of what it
      # rebuilds from, or the next filter change drops it.
      session = within(session, @form, &fill_in(&1, "Search", with: "orders"))
      assert rows(session) == ids(t, [:orders_spy, :orders, :disabled])

      filtered = Map.put(sorted, "tests_name", "orders")
      assert_url(session, "/tests", query_params: filtered)

      reloaded = visit(conn, "/tests?" <> URI.encode_query(filtered))
      assert rows(reloaded) == ids(t, [:orders_spy, :orders, :disabled])
    end

    test "a second click reverses the order", %{conn: conn, tests: t} do
      session =
        conn
        |> visit(@page)
        |> click_button("Name / Description")
        |> click_button("Name / Description")

      assert rows(session) == ids(t, [:disabled, :billing, :orders, :orders_spy])

      assert_url(session, "/tests",
        query_params:
          Map.merge(@base_params, %{"tests_sort" => "name", "tests_sort_dir" => "desc"})
      )
    end

    test "sorting back to the default leaves the URL without a sort", %{conn: conn} do
      conn
      |> visit(@page <> "&tests_sort=priority&tests_sort_dir=desc")
      |> click_button("Priority")
      |> assert_url("/tests", query_params: @base_params)
    end
  end

  describe "label filters" do
    # A test's labels are buttons in its expanded row. The row is opened by
    # deep link — expansion lives in the URL — because the row toggle is a
    # click on the row itself, not a button.
    test "clicking a label narrows the list, and the filter lives in the URL", %{
      conn: conn,
      tests: t
    } do
      session =
        conn
        |> visit(@page <> "&tests_row_expanded=#{t.orders.id}")
        |> click_button("env: prod")
        |> settle_path()

      assert rows(session) == ids(t, [:orders, :billing])

      labelled = Map.put(@base_params, "tests_labels", "env=prod")

      assert_url(session, "/tests",
        query_params: Map.put(labelled, "tests_row_expanded", expanded(t.orders))
      )

      assert_has(session, ~s(button[title="Remove filter env: prod"]))

      reloaded = visit(conn, "/tests?" <> URI.encode_query(labelled))
      assert rows(reloaded) == ids(t, [:orders, :billing])
    end

    test "a second label narrows further; removing one widens again", %{conn: conn, tests: t} do
      session =
        conn
        |> visit(@page <> "&tests_row_expanded=#{t.orders.id}")
        |> click_button("env: prod")
        |> click_button("team: shop")
        |> settle_path()

      assert rows(session) == ids(t, [:orders])
      still_open = %{"tests_row_expanded" => expanded(t.orders)}

      assert_url(session, "/tests",
        query_params:
          @base_params
          |> Map.merge(still_open)
          |> Map.put("tests_labels", "env=prod&team=shop")
      )

      session = click_button(session, ~s(button[title="Remove filter team: shop"]), "team")
      assert rows(session) == ids(t, [:orders, :billing])

      session = session |> click_button("Clear all") |> settle_path()
      assert rows(session) == ids(t, [:orders, :disabled, :billing, :orders_spy])
      assert_url(session, "/tests", query_params: Map.merge(@base_params, still_open))
    end

    test "a hand-edited label param matches nothing and can be removed", %{
      conn: conn,
      tests: t
    } do
      session = visit(conn, @page <> "&tests_labels=%25zz")
      assert rows(session) == []

      session = click_button(session, ~s(button[title="Remove filter %zz: "]), "%zz")
      assert rows(session) == ids(t, [:orders, :disabled, :billing, :orders_spy])
    end
  end

  describe "pagination" do
    test "page 2 keeps the filter and holds the rest of the matches", %{
      conn: conn,
      tenant: tenant,
      tests: t
    } do
      # Twenty per page. With the three existing "orders" tests, twenty more
      # push exactly three onto page 2 — the three with the highest priority
      # numbers, since the default sort is priority ascending.
      extra =
        for n <- 1..20 do
          create_test(tenant, "E orders extra #{n}", :mock, priority: 30 + n)
        end

      session =
        conn
        |> visit(@page)
        |> within(@form, &fill_in(&1, "Search", with: "orders"))
        |> click_button("Next")

      on_page_2 = Enum.map(Enum.take(extra, -2), & &1.id) ++ ids(t, [:orders_spy])
      assert rows(session) == on_page_2

      filtered = Map.put(@base_params, "tests_name", "orders")

      session
      |> assert_has(~s(#{@form} input[name="filters[name]"][value="orders"]))
      |> assert_url("/tests", query_params: Map.put(filtered, "tests_page", "2"))

      # The page is in the URL, so a reload lands on it.
      reloaded = visit(conn, "/tests?" <> URI.encode_query(Map.put(filtered, "tests_page", "2")))
      assert rows(reloaded) == on_page_2

      # Any change that re-queries from the top drops it again.
      session = within(session, @form, &select(&1, "Status", option: "Enabled"))
      assert_url(session, "/tests", query_params: Map.put(filtered, "tests_enabled", "enabled"))
    end

    test "a page past the end shows the last page", %{conn: conn, tenant: tenant, tests: t} do
      for n <- 1..20, do: create_test(tenant, "E orders extra #{n}", :mock, priority: 30 + n)

      session = visit(conn, @page <> "&tests_name=orders&tests_page=9")

      assert List.last(rows(session)) == t.orders_spy.id
      assert_has(session, "span", text: "Page 2")
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp expanded(test), do: ExpansionIds.to_param(MapSet.new([test.id]))

  defp ids(tests, keys), do: Enum.map(keys, &Map.fetch!(tests, &1).id)

  defp create_test(tenant, name, type, opts) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        type: type,
        enabled: Keyword.get(opts, :enabled, true),
        labels: Keyword.get(opts, :labels, %{}),
        priority: Keyword.fetch!(opts, :priority),
        status_code: 200,
        response_text_body: "{}",
        conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
