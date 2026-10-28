defmodule AlterneraProxyWeb.Features.ScenariosListTest do
  @moduledoc """
  The Scenarios tab of the tests page, driven through its filter panel and
  pager the way a user does it, with the rows and URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Scenario

  @page "/tests?tests_tab=scenarios"
  @form "#scenarios-filter-form"
  @table "#scenarios"
  @base_params %{"tests_tab" => "scenarios"}

  setup %{conn: conn} do
    # Scoped to this test process rather than the global app env, so the
    # module stays async.
    global = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.put(global, :scenarios_enabled, true)
    )

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})

    scenarios = %{
      checkout: create_scenario(tenant, "Orders checkout"),
      refund: create_scenario(tenant, "Orders refund", enabled: false),
      nightly: create_scenario(tenant, "Billing nightly", scheduled: true)
    }

    {:ok, conn: log_in_user(conn, user), tenant: tenant, scenarios: scenarios}
  end

  describe "filter panel" do
    # The Status and Schedule selects sat inside the panel's form with
    # handlers that only took a `%{"value" => _}` payload, which a form never
    # sends, so changing either crashed the page.
    test "the Status and Schedule selects narrow the rows", %{conn: conn, scenarios: s} do
      session = within(visit(conn, @page), @form, &select(&1, "Status", option: "Disabled"))
      assert rows(session) == ids(s, [:refund])

      session = within(session, @form, &select(&1, "Status", option: "All"))
      session = within(session, @form, &select(&1, "Schedule", option: "Not Scheduled"))
      assert rows(session) == ids(s, [:refund, :checkout])
    end

    test "each field narrows the rows and is written to the URL", %{conn: conn, scenarios: s} do
      session = visit(conn, @page)
      assert rows(session) == ids(s, [:nightly, :refund, :checkout])

      session = within(session, @form, &fill_in(&1, "Search", with: "orders"))
      assert rows(session) == ids(s, [:refund, :checkout])

      assert_url(session, "/tests",
        query_params: Map.put(@base_params, "scenarios_search", "orders")
      )

      session = within(session, @form, &select(&1, "Status", option: "Enabled"))
      assert rows(session) == ids(s, [:checkout])

      session = within(session, @form, &fill_in(&1, "Search", with: ""))
      assert rows(session) == ids(s, [:nightly, :checkout])

      session = within(session, @form, &select(&1, "Schedule", option: "Scheduled"))
      assert rows(session) == ids(s, [:nightly])

      assert_url(session, "/tests",
        query_params:
          Map.merge(@base_params, %{
            "scenarios_status" => "enabled",
            "scenarios_schedule" => "scheduled"
          })
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{conn: conn, scenarios: s} do
      session = visit(conn, @page <> "&scenarios_search=orders&scenarios_status=disabled")

      assert rows(session) == ids(s, [:refund])

      session
      |> assert_has(~s(#{@form} input[name="search"][value="orders"]))
      |> assert_has(~s(#{@form} select[name="filter_enabled"] option[selected]),
        text: "Disabled"
      )
    end

    test "Clear brings every row back and drops the params", %{conn: conn, scenarios: s} do
      session =
        conn
        |> visit(@page <> "&scenarios_search=orders&scenarios_schedule=not_scheduled")
        |> click_button(~s([aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(s, [:nightly, :refund, :checkout])
      assert_url(session, "/tests", query_params: @base_params)

      assert_has(session, ~s(#{@form} input[name="search"][value=""]))
    end
  end

  describe "pagination" do
    # Twenty per page, and the tab once had no pager at all: only the newest
    # twenty scenarios could ever be seen.
    test "page 2 keeps the filter, survives a reload, and a filter change drops it", %{
      conn: conn,
      tenant: tenant,
      scenarios: s
    } do
      # Newest first: with the two "orders" scenarios from setup, 21 more push
      # the oldest three onto page 2.
      [first_extra | _] = for n <- 1..21, do: create_scenario(tenant, "Orders extra #{n}")
      on_page_2 = [first_extra.id | ids(s, [:refund, :checkout])]

      session =
        conn
        |> visit(@page)
        |> within(@form, &fill_in(&1, "Search", with: "orders"))
        |> click_button("Next")

      assert rows(session) == on_page_2

      filtered = Map.put(@base_params, "scenarios_search", "orders")
      paged = Map.put(filtered, "scenarios_page", "2")

      session
      |> assert_has(~s(#{@form} input[name="search"][value="orders"]))
      |> assert_url("/tests", query_params: paged)

      # The page is in the URL, so a reload lands on it.
      reloaded = visit(conn, "/tests?" <> URI.encode_query(paged))
      assert rows(reloaded) == on_page_2
      assert_has(reloaded, "span", text: "Page 2")

      # A filter change re-queries from the top and drops it again.
      session = within(session, @form, &select(&1, "Status", option: "Enabled"))
      assert length(rows(session)) == 20

      assert_url(session, "/tests",
        query_params: Map.put(filtered, "scenarios_status", "enabled")
      )

      # So does Previous back to page 1.
      session = session |> click_button("Next") |> click_button("Previous")

      assert_url(session, "/tests",
        query_params: Map.put(filtered, "scenarios_status", "enabled")
      )
    end

    test "a page past the end shows the last page", %{
      conn: conn,
      tenant: tenant,
      scenarios: s
    } do
      [first_extra | _] = for n <- 1..21, do: create_scenario(tenant, "Orders extra #{n}")

      session = conn |> visit(@page <> "&scenarios_page=9")

      assert rows(session) == [first_extra.id | ids(s, [:nightly, :refund, :checkout])]
      assert_has(session, "span", text: "Page 2")
      assert_url(session, "/tests", query_params: Map.put(@base_params, "scenarios_page", "2"))
    end
  end

  # The tab publishes its URL through the parent, as a message the view sends
  # itself, so the patch can land after the action that caused it has read
  # the path. A render round-trips through the view, which puts the patch in
  # the test's mailbox first; `settle_path/1` then moves the session onto it.

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(scenarios, keys), do: Enum.map(keys, &Map.fetch!(scenarios, &1).id)

  defp create_scenario(tenant, name, opts \\ []) do
    scheduled? = Keyword.get(opts, :scheduled, false)

    Scenario
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        steps: [],
        enabled: Keyword.get(opts, :enabled, true),
        schedule_enabled: scheduled?,
        cron_schedule: if(scheduled?, do: "0 3 * * *")
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
