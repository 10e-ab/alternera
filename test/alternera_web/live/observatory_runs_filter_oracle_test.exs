defmodule AlterneraWeb.ObservatoryRunsFilterOracleTest do
  @moduledoc """
  The Observatory's run list writes its filters twice: as an Ash query
  (`apply_filters/3` plus the type and time-range clauses) for the rows it
  lists, and as a predicate (`run_passes_filters?/3`) that decides whether a
  run announced over PubSub — created, started, completed — is inserted,
  updated in place or removed. When the two drift the list shows one set of
  runs until the next reload and a different set afterwards.

  The predicate is private, so this compares the rows a cold `live/2` renders
  against the rows a mounted view ends up with after every run is walked
  through its lifecycle with the same broadcasts the worker sends.

  ## Ordering

  Every handler re-reads the run by id, so a live row only renders while its
  row exists: the view is mounted *before* the runs are created. Each
  broadcast is delivered and rendered before the next action, so a handler
  sees the run in the state it had when the real broadcast would have left.

  A `run_created` the predicate rejects falls back to a full reload, which
  makes the live set equal the query set whatever the predicate says, and
  also erases any earlier wrong insert. So the property compares after every
  run rather than once at the end, and only the predicate admitting a run the
  query excludes is visible — which is the direction that matters.

  ## Isolation

  The `observatory:runs` topic is global, and a broadcast from any
  concurrent test (the async TestWorker tests are outside every group) names
  a run this sandbox cannot read. The page answers that with a full reload,
  which erases exactly the wrong insert this property is looking for. So the
  page here subscribes to a topic of this test's own
  (`ScopedEnv` `:observatory_runs_topic`, which `ObservatoryLive` reads), and
  every message it gets is one this test delivered; the module runs async
  and outside the `:observatory` group.
  """

  use AlterneraWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import Alternera.FilterGenerators
  import Alternera.TestHelpers
  import AlterneraWeb.ListHelpers

  alias Alternera.Observatory.TestRun

  @actor Alternera.SystemActor.new()
  @table "#observatory-runs"
  @page "/observatory"

  setup %{conn: conn} do
    # A topic no broadcaster uses: the page hears only what `deliver/2` sends.
    Alternera.ScopedEnv.put_test_override(
      :observatory_runs_topic,
      "observatory:runs:oracle-#{System.unique_integer([:positive])}"
    )

    features = Application.get_env(:alternera, :features, %{})

    Alternera.Licensing.put_test_override(
      :features,
      Map.put(features, :observatory_enabled, true)
    )

    tenant = create_tenant()

    admin =
      create_user(%{
        name: "Observatory Oracle Admin",
        current_tenant_id: tenant.id,
        is_super_admin: true,
        timezone: "UTC"
      })

    {:ok, conn: log_in_user(conn, admin)}
  end

  # Up to 20 runs of up to 11 page mounts each: about 3 s on an idle machine,
  # but past the default 60 s when four test partitions share the cores.
  @tag timeout: 240_000
  property "listed and live runs agree for any filter", %{conn: conn} do
    check all(
            rows <- list_of(observatory_run_gen(), min_length: 5, max_length: 10),
            {tab, filters} <- observatory_filters_gen(),
            max_runs: oracle_max_runs(20)
          ) do
      delete_runs()

      filters = resolve_run_id(filters)
      query_string = encode_observatory_filters(tab, filters)

      # Mounted while there are no runs, so everything the table ends up
      # showing arrived over PubSub.
      {:ok, live_view, _html} = live(conn, @page <> "?" <> query_string)
      assert visible_row_ids(live_view, @table) == []

      # Compared after EVERY run, not once at the end: a later rejected
      # `run_created` reloads the list and would erase a wrong insert made
      # before it, so a final comparison almost never sees the drift.
      runs =
        Enum.reduce(rows, [], fn row, runs ->
          runs = [walk_run(live_view, row) | runs]
          live_set = MapSet.new(visible_row_ids(live_view, @table))

          {:ok, query_view, _html} = live(conn, @page <> "?" <> query_string)
          listed = MapSet.new(visible_row_ids(query_view, @table))

          assert listed == live_set, difference_message(listed, live_set, tab, filters, runs)

          runs
        end)

      {:ok, query_view, _html} = live(conn, @page <> "?" <> query_string)
      record_coverage(MapSet.new(visible_row_ids(query_view, @table)), runs)
    end

    {matched, dropped} = coverage()

    assert matched > 0, "no generated filter matched any generated run"
    assert dropped > 0, "every generated filter matched every generated run; nothing is narrowing"
  end

  # The property cannot see a mistake the query and the predicate share, and
  # every run it creates is recorded now, inside the default window. These pin
  # the custom range on its own.
  describe "a custom time range" do
    # Formatted as the page formats its own default range and as a
    # `datetime-local` input submits it: no seconds.
    defp custom_range(from_offset, to_offset) do
      now = DateTime.utc_now()

      [
        {"tab", "load"},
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

    defp a_run do
      TestRun.create!(
        %{type: :load, protocol: "http", payload: "small", trigger: :manual},
        actor: @actor
      )
    end

    test "lists a run inside it", %{conn: conn} do
      run = a_run()

      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-60, 60))

      assert visible_row_ids(view, @table) == [run.id]
    end

    test "does not list a run from before it", %{conn: conn} do
      a_run()

      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(60, 120))

      assert visible_row_ids(view, @table) == []
    end

    test "does not list a run from after it", %{conn: conn} do
      a_run()

      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-24 * 60 - 60, -24 * 60))

      assert visible_row_ids(view, @table) == []
    end

    test "keeps a live run out of a range that has already ended", %{conn: conn} do
      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-24 * 60 - 60, -24 * 60))

      run = a_run()
      deliver(view, {:run_created, run.id})

      assert visible_row_ids(view, @table) == []
    end
  end

  # Takes a generated run from creation to its final status, delivering each
  # broadcast `TestWorker` sends along the way.
  defp walk_run(view, %{attrs: attrs, final_status: final_status}) do
    run = TestRun.create!(attrs, actor: @actor)
    deliver(view, {:run_created, run.id})

    if final_status != :pending do
      TestRun.start!(run, actor: @actor)
      deliver(view, {:run_started, run.id})
    end

    if final_status in [:passed, :failed, :error] do
      TestRun.complete!(
        run.id,
        %{status: final_status, finished_at: DateTime.utc_now(), total_tests: 1},
        actor: @actor
      )

      deliver(view, {:run_completed, run.id})
    end

    Map.put(run, :final_status, final_status)
  end

  defp deliver(view, message) do
    send(view.pid, message)
    render(view)
  end

  defp resolve_run_id(%{"run_id" => placeholder} = filters)
       when placeholder in [:shared_prefix, :shared_prefix_upcased] do
    prefix = String.slice(Uniq.UUID.uuid7(), 0, 8)

    prefix =
      if placeholder == :shared_prefix_upcased, do: String.upcase(prefix), else: prefix

    Map.put(filters, "run_id", prefix)
  end

  defp resolve_run_id(filters), do: filters

  defp delete_runs do
    Alternera.Repo.delete_all("observatory_test_runs")
    :ok
  end

  @coverage_key :observatory_oracle_coverage

  defp record_coverage(listed, rows) do
    {matched, dropped} = coverage()

    Process.put(
      @coverage_key,
      {matched + MapSet.size(listed), dropped + length(rows) - MapSet.size(listed)}
    )
  end

  defp coverage, do: Process.get(@coverage_key, {0, 0})

  defp difference_message(listed, live_set, tab, filters, runs) do
    only_listed = MapSet.difference(listed, live_set)
    only_live = MapSet.difference(live_set, listed)
    by_id = Map.new(runs, &{&1.id, &1})

    """
    listed and live row sets disagree.

    tab: #{tab}
    filter:
    #{inspect(filters, pretty: true)}

    only in the list (#{MapSet.size(only_listed)}):
    #{describe_rows(only_listed, by_id)}
    only in the live table (#{MapSet.size(only_live)}):
    #{describe_rows(only_live, by_id)}
    """
  end

  defp describe_rows(ids, by_id) do
    ids
    |> Enum.map(fn id ->
      case Map.fetch(by_id, id) do
        {:ok, run} ->
          "  #{id} type=#{run.type} status=#{run.final_status} protocol=#{inspect(run.protocol)}" <>
            " payload=#{inspect(run.payload)} target=#{inspect(get_in(run.config, ["target_snapshot", "name"]))}"

        :error ->
          "  #{id} (not one of this run's runs)"
      end
    end)
    |> case do
      [] -> "  (none)"
      lines -> Enum.join(lines, "\n")
    end
  end
end
