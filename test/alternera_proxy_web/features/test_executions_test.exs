defmodule AlterneraProxyWeb.Features.TestExecutionsTest do
  @moduledoc """
  The Executions tab of the tests page, driven through its filter panel and
  pager the way a user does it, with the rows and URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test.

  Live rows are pushed at a mounted view: the tab re-reads a live execution
  from the database to load its test name, so a live row only renders while
  its record exists (see `ExecutionsTabFilterOracleTest`).
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.StreamTypes
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution

  @page "/tests?tests_tab=executions"
  @form "#executions-filter-form"
  @table "#test-executions-table"
  @base_params %{"tests_tab" => "executions"}

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})

    tests = %{
      orders_mock: create_test(tenant, "Orders mock", :mock),
      orders_spy: create_test(tenant, "Orders spy", :spy),
      billing_mock: create_test(tenant, "Billing mock", :mock)
    }

    {:ok, conn: log_in_user(conn, user), tenant: tenant, tests: tests}
  end

  # Newest first, so the rows read back in reverse order of creation.
  defp seed(tenant, t) do
    mock = record(tenant, t.orders_mock)
    spy = record(tenant, t.orders_spy, execution_result: :failure)
    billing = record(tenant, t.billing_mock)

    %{mock: mock, spy: spy, billing: billing}
  end

  describe "filter panel" do
    test "each field narrows the rows and is written to the URL", %{
      conn: conn,
      tenant: tenant,
      tests: t
    } do
      e = seed(tenant, t)

      session = visit(conn, @page)
      assert rows(session) == ids(e, [:billing, :spy, :mock])

      session = within(session, @form, &fill_in(&1, "Test Name", with: "orders"))
      assert rows(session) == ids(e, [:spy, :mock])

      assert_url(session, "/tests",
        query_params: Map.put(@base_params, "tests_exec_name", "orders")
      )

      session = within(session, @form, &select(&1, "Result", option: "Failure"))
      assert rows(session) == ids(e, [:spy])

      session = within(session, @form, &select(&1, "Type", option: "Mock"))
      assert rows(session) == []

      session = within(session, @form, &select(&1, "Result", option: "All Results"))
      assert rows(session) == ids(e, [:mock])

      session = within(session, @form, &select(&1, "Time Range", option: "Last 24 hours"))
      assert rows(session) == ids(e, [:mock])

      assert_url(session, "/tests",
        query_params:
          Map.merge(@base_params, %{
            "tests_exec_name" => "orders",
            "tests_exec_type" => "mock",
            "time_range" => "1440"
          })
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{
      conn: conn,
      tenant: tenant,
      tests: t
    } do
      e = seed(tenant, t)

      session =
        visit(conn, @page <> "&tests_exec_name=orders&tests_exec_type=spy&tests_result=failure")

      assert rows(session) == ids(e, [:spy])

      session
      |> assert_has(~s(#{@form} input[name="test_name"][value="orders"]))
      |> assert_has(~s(#{@form} select[name="type"] option[selected]), text: "Spy")
      |> assert_has(~s(#{@form} select[name="result"] option[selected]), text: "Failure")
    end

    test "Clear brings every row back and drops the params", %{
      conn: conn,
      tenant: tenant,
      tests: t
    } do
      e = seed(tenant, t)

      session =
        conn
        |> visit(@page <> "&tests_exec_name=orders&tests_exec_type=spy")
        |> click_button(~s([aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(e, [:billing, :spy, :mock])
      assert_url(session, "/tests", query_params: @base_params)

      assert_has(session, ~s(#{@form} input[name="test_name"][value=""]))
    end
  end

  # The tests list filters on `tests_type` too. The Executions tab once
  # wrote and read the same param, so each tab's Type filter narrowed the
  # other as soon as the user switched tabs.
  describe "the Type filter of each tab stays on its own tab" do
    test "the tests list's Type does not narrow the executions", %{
      conn: conn,
      tenant: tenant,
      tests: t
    } do
      e = seed(tenant, t)

      session =
        conn
        |> visit("/tests?tests_view=table")
        |> within("#tests-filter-form-mock-spy", &select(&1, "Type", option: "Spies"))
        |> click_button(~s([data-tab-item][phx-value-tab="executions"]), "Executions")

      assert rows(session) == ids(e, [:billing, :spy, :mock])

      assert_url(session, "/tests",
        query_params: %{
          "tests_tab" => "executions",
          "tests_view" => "table",
          "tests_type" => "spy"
        }
      )

      # Clearing the executions' filters leaves the list's filter alone.
      session
      |> within(@form, &select(&1, "Type", option: "Mock"))
      |> click_button(~s([aria-label="Clear Filters"]), "Clear")
      |> assert_url("/tests",
        query_params: %{
          "tests_tab" => "executions",
          "tests_view" => "table",
          "tests_type" => "spy"
        }
      )
    end

    test "the executions' Type does not narrow the tests list", %{conn: conn, tests: t} do
      session =
        conn
        |> visit(@page <> "&tests_view=table")
        |> within(@form, &select(&1, "Type", option: "Mock"))
        |> click_button(~s([data-tab-item][phx-value-tab="mocks_spies"]), "Mocks & Spies")

      assert t.orders_spy.id in visible_row_ids(session, "#tests-list-mock-spy")

      assert_has(
        session,
        ~s(#tests-filter-form-mock-spy select[name="filters[type]"] option[selected]),
        text: "All"
      )
    end
  end

  describe "pagination" do
    test "page 2 keeps the filter, survives a reload, and a filter change drops it", %{
      conn: conn,
      tenant: tenant,
      tests: t
    } do
      # Fifty per page: 51 "orders" executions put exactly the oldest on page 2.
      [oldest | _] = for _ <- 1..51, do: record(tenant, t.orders_mock)
      record(tenant, t.billing_mock)

      session =
        conn
        |> visit(@page)
        |> within(@form, &fill_in(&1, "Test Name", with: "orders"))
        |> click_button("Next")

      assert rows(session) == [oldest.id]

      filtered = Map.put(@base_params, "tests_exec_name", "orders")
      paged = Map.put(filtered, "tests_exec_page", "2")

      session
      |> assert_has(~s(#{@form} input[name="test_name"][value="orders"]))
      |> assert_url("/tests", query_params: paged)

      # The page is in the URL, so a reload lands on it.
      reloaded = visit(conn, "/tests?" <> URI.encode_query(paged))
      assert rows(reloaded) == [oldest.id]
      assert_has(reloaded, "span", text: "Page 2 of 2")

      # A filter change re-queries from the top and drops it again.
      session = within(session, @form, &select(&1, "Result", option: "Success"))
      assert length(rows(session)) == 50
      with_result = Map.put(filtered, "tests_result", "success")
      assert_url(session, "/tests", query_params: with_result)

      # So does a time range change.
      session =
        session
        |> click_button("Next")
        |> within(@form, &select(&1, "Time Range", option: "Last 8 hours"))

      assert_url(session, "/tests", query_params: Map.put(with_result, "time_range", "480"))

      # And Previous back to page 1.
      session = session |> click_button("Next") |> click_button("Previous")
      assert_url(session, "/tests", query_params: Map.put(with_result, "time_range", "480"))
    end

    test "a page past the end shows the last page", %{conn: conn, tenant: tenant, tests: t} do
      [oldest | _] = for _ <- 1..51, do: record(tenant, t.orders_mock)

      session = conn |> visit(@page <> "&tests_exec_page=9")

      assert rows(session) == [oldest.id]
      assert_has(session, "span", text: "Page 2 of 2")
      assert_url(session, "/tests", query_params: Map.put(@base_params, "tests_exec_page", "2"))
    end
  end

  describe "live executions" do
    test "only a live execution matching the filter is added", %{
      conn: conn,
      tenant: tenant,
      tests: t
    } do
      session = visit(conn, @page <> "&tests_exec_name=orders&tests_exec_type=spy")
      assert rows(session) == []

      match = record(tenant, t.orders_spy)
      wrong_type = record(tenant, t.orders_mock)
      wrong_name = record(tenant, t.billing_mock, execution_type: :spy)

      push_live(session.view, StreamTypes.test_executions(tenant.id), [
        {:test_execution, wrong_type},
        {:test_execution, match},
        {:test_execution, wrong_name}
      ])

      assert rows(session) == [match.id]
    end
  end

  # The tab publishes its URL through the parent, as a message the view sends
  # itself, so the patch can land after the action that caused it has read
  # the path. A render round-trips through the view, which puts the patch in
  # the test's mailbox first; `settle_path/1` then moves the session onto it.

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(executions, keys), do: Enum.map(keys, &Map.fetch!(executions, &1).id)

  defp create_test(tenant, name, type) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        type: type,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_text_body: "{}",
        conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record(tenant, test, attrs \\ []) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          execution_type: test.type,
          execution_result: :success,
          match_type: :conditions
        },
        Map.new(attrs)
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
