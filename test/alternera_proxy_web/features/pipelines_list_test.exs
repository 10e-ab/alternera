defmodule AlterneraProxyWeb.Features.PipelinesListTest do
  @moduledoc """
  The Pipelines list, driven through its filter panel, table headers,
  label buttons and pager the way a user does it: fields found by their
  labels, buttons clicked by their text, and the rows and URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  @page "/pipelines?pipelines_view=table"
  @form "#pipelines-filter-form"
  @table "#pipelines-table"
  @base_params %{"pipelines_view" => "table"}

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})

    pipelines = %{
      orders:
        create_pipeline(tenant, "B orders pipeline", "orders.example.com",
          priority: 10,
          labels: %{"env" => "prod", "team" => "shop"}
        ),
      billing:
        create_pipeline(tenant, "C billing pipeline", "billing.example.com",
          priority: 100,
          labels: %{"env" => "prod"}
        ),
      continuing:
        create_pipeline(tenant, "A orders continue", "orders.internal",
          priority: 200,
          continue: true,
          labels: %{"env" => "staging"}
        ),
      disabled:
        create_pipeline(tenant, "D orders disabled", "legacy.example.com",
          priority: 20,
          enabled: false
        )
    }

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipelines: pipelines}
  end

  describe "filter panel" do
    test "each field narrows the rows and is written to the URL", %{conn: conn, pipelines: r} do
      session = visit(conn, @page)
      assert rows(session) == ids(r, [:orders, :disabled, :billing, :continuing])

      session = within(session, @form, &fill_in(&1, "Name/Description", with: "orders"))
      assert rows(session) == ids(r, [:orders, :disabled, :continuing])

      assert_url(session, "/pipelines",
        query_params: Map.put(@base_params, "pipelines_list_name", "orders")
      )

      session = within(session, @form, &fill_in(&1, "Pattern", with: "orders"))
      assert rows(session) == ids(r, [:orders, :continuing])

      session = within(session, @form, &select(&1, "Status", option: "Enabled"))
      assert rows(session) == ids(r, [:orders, :continuing])

      session = within(session, @form, &select(&1, "Pivot", option: "Continue"))
      assert rows(session) == ids(r, [:continuing])

      assert_url(session, "/pipelines",
        query_params:
          Map.merge(@base_params, %{
            "pipelines_list_name" => "orders",
            "pipelines_list_pattern" => "orders",
            "pipelines_list_enabled" => "enabled",
            "pipelines_list_pivot" => "continue"
          })
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{conn: conn, pipelines: r} do
      session =
        visit(
          conn,
          @page <>
            "&pipelines_list_name=orders&pipelines_list_pattern=example" <>
            "&pipelines_list_enabled=enabled&pipelines_list_pivot=upstream"
        )

      assert rows(session) == ids(r, [:orders])

      session
      |> assert_has(~s(#{@form} input[name="filters[name]"][value="orders"]))
      |> assert_has(~s(#{@form} input[name="filters[pattern]"][value="example"]))
      |> assert_has(~s(#{@form} select[name="filters[enabled]"] option[selected]),
        text: "Enabled"
      )
      |> assert_has(~s(#{@form} select[name="filters[pivot]"] option[selected]), text: "Upstream")
    end

    test "Pivot finds an Upstream inside a response cache, alone or in a Try", %{
      conn: conn,
      tenant: tenant
    } do
      upstream = %{"id" => "upstream", "type" => "upstream"}

      cache = %{
        "id" => "rc",
        "type" => "around",
        "plugin" => "response_cache",
        "settings" => %{},
        "steps" => [upstream]
      }

      try_node = %{
        "id" => "t",
        "type" => "try",
        "steps" => [cache],
        "catches" => [%{"steps" => [], "then" => "continue"}]
      }

      respond = %{"id" => "r", "plugin" => "respond", "settings" => %{"status" => 200}}

      cached =
        create_pipeline(tenant, "E cachey cached", "cachey.example.com",
          priority: 30,
          implementation: [cache]
        )

      in_try =
        create_pipeline(tenant, "F cachey in try", "cachey.example.com",
          priority: 40,
          implementation: [try_node]
        )

      own =
        create_pipeline(tenant, "G cachey own", "cachey.example.com",
          priority: 50,
          implementation: [respond]
        )

      filtered = fn pivot ->
        conn
        |> visit(@page <> "&pipelines_list_name=cachey&pipelines_list_pivot=#{pivot}")
        |> rows()
      end

      assert filtered.("upstream") == [cached.id, in_try.id]
      assert filtered.("continue") == []
      assert filtered.("none") == [own.id]
    end

    test "Clear brings every row back and drops the params", %{conn: conn, pipelines: r} do
      session =
        conn
        |> visit(@page <> "&pipelines_list_name=orders&pipelines_list_enabled=disabled")
        |> click_button(~s(#{@form} [aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(r, [:orders, :disabled, :billing, :continuing])
      assert_url(session, "/pipelines", query_params: @base_params)

      assert_has(session, ~s(#{@form} input[name="filters[name]"][value=""]))
    end

    test "the filters stay in the URL behind the editor", %{conn: conn, pipelines: r} do
      filtered = Map.put(@base_params, "pipelines_list_name", "orders")

      session =
        conn
        |> visit("/pipelines/new?" <> URI.encode_query(filtered))

      assert_url(session, "/pipelines/new", query_params: filtered)
      assert rows(session) == ids(r, [:orders, :disabled, :continuing])
    end
  end

  describe "sorting" do
    test "a header click sorts, and the sort outlives a filter change and a reload", %{
      conn: conn,
      pipelines: r
    } do
      session = conn |> visit(@page) |> click_button("Name / Description")
      assert rows(session) == ids(r, [:continuing, :orders, :billing, :disabled])

      sorted = Map.merge(@base_params, %{"sort_by" => "name", "sort_dir" => "asc"})
      assert_url(session, "/pipelines", query_params: sorted)

      session = within(session, @form, &fill_in(&1, "Name/Description", with: "orders"))
      assert rows(session) == ids(r, [:continuing, :orders, :disabled])

      filtered = Map.put(sorted, "pipelines_list_name", "orders")
      assert_url(session, "/pipelines", query_params: filtered)

      reloaded = visit(conn, "/pipelines?" <> URI.encode_query(filtered))
      assert rows(reloaded) == ids(r, [:continuing, :orders, :disabled])
    end

    test "a second click reverses the order", %{conn: conn, pipelines: r} do
      session =
        conn
        |> visit(@page)
        |> click_button("Name / Description")
        |> click_button("Name / Description")

      assert rows(session) == ids(r, [:disabled, :billing, :orders, :continuing])

      assert_url(session, "/pipelines",
        query_params: Map.merge(@base_params, %{"sort_by" => "name", "sort_dir" => "desc"})
      )
    end

    test "sorting back to the default leaves the URL without a sort", %{conn: conn} do
      conn
      |> visit(@page <> "&sort_by=priority&sort_dir=desc")
      |> click_button("Priority")
      |> assert_url("/pipelines", query_params: @base_params)
    end
  end

  describe "label filters" do
    # A pipeline's labels are buttons in its expanded row. The row is opened by
    # deep link — expansion lives in the URL — because the row toggle is a
    # click on the row itself, not a button.
    test "clicking a label narrows the list, and the filter lives in the URL", %{
      conn: conn,
      pipelines: r
    } do
      open = %{"pipelines_row_expanded" => r.orders.id}

      session =
        conn
        |> visit(@page <> "&pipelines_row_expanded=#{r.orders.id}")
        |> click_button("env: prod")
        |> settle_path()

      assert rows(session) == ids(r, [:orders, :billing])

      labelled = Map.put(@base_params, "pipelines_list_labels", "env=prod")
      assert_url(session, "/pipelines", query_params: Map.merge(labelled, open))

      assert_has(session, ~s(button[title="Remove filter env: prod"]))

      reloaded = visit(conn, "/pipelines?" <> URI.encode_query(labelled))
      assert rows(reloaded) == ids(r, [:orders, :billing])
    end

    test "a second label narrows further; removing one widens again", %{conn: conn, pipelines: r} do
      open = %{"pipelines_row_expanded" => r.orders.id}

      session =
        conn
        |> visit(@page <> "&pipelines_row_expanded=#{r.orders.id}")
        |> click_button("env: prod")
        |> click_button("team: shop")
        |> settle_path()

      assert rows(session) == ids(r, [:orders])

      assert_url(session, "/pipelines",
        query_params:
          @base_params
          |> Map.merge(open)
          |> Map.put("pipelines_list_labels", "env=prod&team=shop")
      )

      session = click_button(session, ~s(button[title="Remove filter team: shop"]), "team")
      assert rows(session) == ids(r, [:orders, :billing])

      session = session |> click_button("Clear all") |> settle_path()
      assert rows(session) == ids(r, [:orders, :disabled, :billing, :continuing])
      assert_url(session, "/pipelines", query_params: Map.merge(@base_params, open))
    end

    # The tree groups by host by default and starts collapsed, so a pipeline shows
    # as its host's group.
    test "the tree view filters by label too", %{conn: conn, pipelines: r} do
      session =
        conn
        |> visit("/pipelines?pipelines_list_labels=env%3Dstaging")
        |> assert_has("#pipelines-labels-view", text: r.continuing.host_pattern)

      refute_has(session, "#pipelines-labels-view", text: r.orders.host_pattern)
    end

    test "a host label sorts a pipeline under that host, not its host pattern", %{
      conn: conn,
      tenant: tenant,
      pipelines: r
    } do
      labelled =
        create_pipeline(tenant, "Z private callee", "*",
          priority: 300,
          labels: %{"host" => "orders.internal"}
        )

      # The tree starts collapsed: its headers are the groups.
      conn
      |> visit("/pipelines")
      |> assert_has("#pipelines-labels-view", text: "orders.internal")
      |> refute_has("#pipelines-labels-view", text: "*")

      session = visit(conn, @page <> "&pipelines_list_labels=host%3Dorders.internal")

      assert_has(session, @table, text: labelled.name)
      assert_has(session, @table, text: r.continuing.name)
      refute_has(session, @table, text: r.orders.name)
    end

    test "a hand-edited label param matches nothing and can be removed", %{
      conn: conn,
      pipelines: r
    } do
      session = visit(conn, @page <> "&pipelines_list_labels=%25zz")
      assert rows(session) == []

      session = click_button(session, ~s(button[title="Remove filter %zz: "]), "%zz")
      assert rows(session) == ids(r, [:orders, :disabled, :billing, :continuing])
    end
  end

  describe "pagination" do
    test "page 2 keeps the filter and holds the rest of the matches", %{
      conn: conn,
      tenant: tenant,
      pipelines: r
    } do
      # Twenty per page. With the three existing "orders" pipelines, twenty more
      # push exactly three onto page 2 — the three with the highest priority
      # numbers, since the default sort is priority ascending.
      extra =
        for n <- 1..20 do
          create_pipeline(tenant, "E orders extra #{n}", "extra.example.com", priority: 30 + n)
        end

      session =
        conn
        |> visit(@page)
        |> within(@form, &fill_in(&1, "Name/Description", with: "orders"))
        |> click_button("Next")

      on_page_2 = Enum.map(Enum.take(extra, -2), & &1.id) ++ ids(r, [:continuing])
      assert rows(session) == on_page_2

      filtered = Map.put(@base_params, "pipelines_list_name", "orders")

      session
      |> assert_has(~s(#{@form} input[name="filters[name]"][value="orders"]))
      |> assert_url("/pipelines", query_params: Map.put(filtered, "pipelines_list_page", "2"))

      # The page is in the URL, so a reload lands on it.
      reloaded =
        visit(
          conn,
          "/pipelines?" <> URI.encode_query(Map.put(filtered, "pipelines_list_page", "2"))
        )

      assert rows(reloaded) == on_page_2

      # Any change that re-queries from the top drops it again.
      session = within(session, @form, &select(&1, "Status", option: "Enabled"))

      assert_url(session, "/pipelines",
        query_params: Map.put(filtered, "pipelines_list_enabled", "enabled")
      )

      session = click_button(session, "Next")
      session = click_button(session, "Priority")

      assert_url(session, "/pipelines",
        query_params:
          Map.merge(filtered, %{
            "pipelines_list_enabled" => "enabled",
            "sort_by" => "priority",
            "sort_dir" => "desc"
          })
      )
    end

    test "a page past the end shows the last page", %{conn: conn, tenant: tenant, pipelines: r} do
      for n <- 1..20 do
        create_pipeline(tenant, "E orders extra #{n}", "extra.example.com", priority: 30 + n)
      end

      session = visit(conn, @page <> "&pipelines_list_name=orders&pipelines_list_page=9")

      assert List.last(rows(session)) == r.continuing.id
      assert_has(session, "span", text: "Page 2")
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(pipelines, keys), do: Enum.map(keys, &Map.fetch!(pipelines, &1).id)

  defp create_pipeline(tenant, name, host_pattern, opts) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        description: "Feature test pipeline",
        host_pattern: host_pattern,
        priority: Keyword.fetch!(opts, :priority),
        enabled: Keyword.get(opts, :enabled, true),
        # Implementation's pivot: the old Continue Processing switch's two values.
        implementation:
          Keyword.get_lazy(opts, :implementation, fn ->
            [
              if(Keyword.get(opts, :continue, false),
                do: %{"id" => "continue", "type" => "continue"},
                else: %{"id" => "upstream", "type" => "upstream"}
              )
            ]
          end),
        labels: Keyword.get(opts, :labels, %{}),
        conditions: []
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
