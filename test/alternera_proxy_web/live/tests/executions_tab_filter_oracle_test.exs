defmodule AlterneraProxyWeb.Tests.ExecutionsTabFilterOracleTest do
  @moduledoc """
  The test executions tab writes every filter twice: as an Ash query
  (`apply_execution_filters/2`) for the rows it lists, and as a predicate
  (`execution_passes_filters?/2`) for executions arriving live. When the two
  drift the table shows one set of rows until the next reload and a different
  set afterwards.

  The predicate is private, so this compares the rows a cold `live/2` renders
  against the rows left after the same executions are pushed at a mounted
  view.

  ## Ordering

  As on the pipeline executions tab, the rows are NOT deleted before the live view
  is pushed at: `load_execution_for_stream/2` re-reads the execution from the
  database to load its test name, so a live row only renders while its row
  exists. The live view is mounted *before* the executions are created
  instead, which leaves its table empty until the push.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import AlterneraProxy.FilterGenerators
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  alias AlterneraProxy.StreamTypes
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution

  @table "#test-executions-table"
  @page "/tests"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Test Executions Oracle User",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    tests = Enum.map(test_execution_test_names(), &create_mock(tenant, &1))

    {:ok, conn: log_in_user(conn, user), tenant: tenant, tests: tests}
  end

  property "listed and live executions agree for any filter", %{
    conn: conn,
    tenant: tenant,
    tests: tests
  } do
    stream = StreamTypes.test_executions(tenant.id)

    check all(
            rows <- list_of(test_execution_gen(length(tests)), min_length: 6, max_length: 12),
            filters <- test_execution_filters_gen(),
            max_runs: oracle_max_runs(20)
          ) do
      delete_test_executions(tenant)

      query_string = encode_test_execution_filters(filters)

      # Mounted while the tenant has no executions, so its table starts empty
      # and everything it ends up showing arrived over the stream.
      {:ok, live_view, _html} = live(conn, @page <> "?" <> query_string)
      assert visible_row_ids(live_view, @table) == []

      records =
        Enum.map(rows, fn %{test_index: index, attrs: attrs} ->
          record_execution(tenant, Enum.at(tests, index), attrs)
        end)

      push_live(live_view, stream, Enum.map(records, &{:test_execution, &1}))
      live_set = MapSet.new(visible_row_ids(live_view, @table))

      {:ok, query_view, _html} = live(conn, @page <> "?" <> query_string)
      listed = MapSet.new(visible_row_ids(query_view, @table))

      assert listed == live_set, difference_message(listed, live_set, filters, records, tests)

      record_coverage(listed, rows)
    end

    {matched, dropped} = coverage()

    assert matched > 0, "no generated filter matched any generated execution"

    assert dropped > 0,
           "every generated filter matched every generated execution; nothing is narrowing"
  end

  # The property compares the two sides against each other, and every row it
  # generates is recorded now, inside the default window. A custom range is
  # the one way a live execution can fall outside the list's window, so it is
  # pinned here instead.
  describe "a custom time range" do
    defp custom_range(from_offset, to_offset) do
      now = DateTime.utc_now()

      [
        {"tests_tab", "executions"},
        {"time_range", "custom"},
        {"date_from", local_minute(now, from_offset)},
        {"date_to", local_minute(now, to_offset)}
      ]
      |> URI.encode_query()
    end

    defp local_minute(now, minutes) do
      now
      |> DateTime.add(minutes, :minute)
      |> DateTime.to_naive()
      |> NaiveDateTime.to_iso8601()
      |> String.slice(0, 16)
    end

    test "lists an execution inside it", %{conn: conn, tenant: tenant, tests: tests} do
      execution = record_execution(tenant, hd(tests), %{})

      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-60, 60))

      assert visible_row_ids(view, @table) == [execution.id]
    end

    test "does not list an execution outside it", %{conn: conn, tenant: tenant, tests: tests} do
      record_execution(tenant, hd(tests), %{})

      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-24 * 60 - 60, -24 * 60))

      assert visible_row_ids(view, @table) == []
    end

    test "keeps a live execution out of a range that has already ended", %{
      conn: conn,
      tenant: tenant,
      tests: tests
    } do
      stream = StreamTypes.test_executions(tenant.id)
      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-24 * 60 - 60, -24 * 60))

      execution = record_execution(tenant, hd(tests), %{})
      push_live(view, stream, [{:test_execution, execution}])

      assert visible_row_ids(view, @table) == []
    end

    test "admits a live execution into a range that is still open", %{
      conn: conn,
      tenant: tenant,
      tests: tests
    } do
      stream = StreamTypes.test_executions(tenant.id)
      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-60, 60))

      execution = record_execution(tenant, hd(tests), %{})
      push_live(view, stream, [{:test_execution, execution}])

      assert visible_row_ids(view, @table) == [execution.id]
    end
  end

  defp create_mock(tenant, name) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_text_body: ~s({"ok": true}),
        conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record_execution(tenant, test, attrs) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          execution_type: :mock,
          execution_result: :success,
          match_type: :conditions
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp delete_test_executions(tenant) do
    import Ecto.Query, only: [from: 2]

    AlterneraProxy.Repo.delete_all(
      from(e in "test_executions",
        where: e.tenant_id == type(^tenant.id, :binary_id)
      )
    )

    :ok
  end

  @coverage_key :test_execution_oracle_coverage

  defp record_coverage(listed, rows) do
    {matched, dropped} = coverage()

    Process.put(
      @coverage_key,
      {matched + MapSet.size(listed), dropped + length(rows) - MapSet.size(listed)}
    )
  end

  defp coverage, do: Process.get(@coverage_key, {0, 0})

  defp difference_message(listed, live_set, filters, records, tests) do
    only_listed = MapSet.difference(listed, live_set)
    only_live = MapSet.difference(live_set, listed)
    by_id = Map.new(records, &{&1.id, &1})
    names = Map.new(tests, &{&1.id, &1.name})

    """
    listed and live row sets disagree.

    filter:
    #{inspect(filters, pretty: true)}

    only in the list (#{MapSet.size(only_listed)}):
    #{describe_rows(only_listed, by_id, names)}
    only in the live table (#{MapSet.size(only_live)}):
    #{describe_rows(only_live, by_id, names)}
    """
  end

  defp describe_rows(ids, by_id, names) do
    ids
    |> Enum.map(fn id ->
      case Map.fetch(by_id, id) do
        {:ok, execution} ->
          "  #{id} test=#{inspect(Map.get(names, execution.test_id))}" <>
            " type=#{execution.execution_type} result=#{execution.execution_result}"

        :error ->
          "  #{id} (not one of this run's executions)"
      end
    end)
    |> case do
      [] -> "  (none)"
      lines -> Enum.join(lines, "\n")
    end
  end
end
