defmodule AlterneraProxyWeb.Features.ObservatoryRunsTest do
  @moduledoc """
  The Observatory's run list, driven through its filter panel and pager the
  way a user does it: fields found by their labels, buttons clicked by their
  text, and the rows and URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test.

  Runs are not tenant-scoped and the `observatory:runs` topic is global; see
  the comment on `use` for why this still runs async.
  """

  # async, grouped: runs and `oban_jobs` rows sit in this test's private
  # sandbox, so no other test sees them. What stays shared is the global
  # `observatory:runs` topic, and the `:observatory` group keeps the modules
  # that broadcast on it or watch it from running at the same time. A
  # broadcast from outside the group (the async TestWorker tests) names a run
  # this sandbox cannot read, which the page answers with a reload of its own
  # list.
  use AlterneraProxyWeb.FeatureCase, async: true, group: :observatory

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Observatory.TestRun

  @actor AlterneraProxy.SystemActor.new()
  @page "/observatory"
  @form "#observatory-filters"
  @table "#observatory-runs"

  setup %{conn: conn} do
    features = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.put(features, :observatory_enabled, true)
    )

    AlterneraProxy.Repo.delete_all("observatory_test_runs")

    tenant = create_tenant()

    admin =
      create_user(%{
        name: "Observatory Feature Admin",
        current_tenant_id: tenant.id,
        is_super_admin: true,
        timezone: "UTC"
      })

    {:ok, conn: log_in_user(conn, admin)}
  end

  describe "filter panel" do
    setup do
      # Created oldest first; the list is newest first.
      runs = %{
        cancelled: create_run(protocol: "http", status: :cancelled),
        large: create_run(protocol: "http", payload: "large", status: :failed),
        beta: create_run(protocol: "https", target: "beta", status: :passed),
        alpha: create_run(protocol: "http", target: "alpha", status: :passed)
      }

      {:ok, runs: runs}
    end

    test "each field narrows the rows and is written to the URL", %{conn: conn, runs: r} do
      session = visit(conn, @page)
      assert rows(session) == ids(r, [:alpha, :beta, :large, :cancelled])

      for {label, option, key, value, expected} <- [
            {"Status", "Passed", "filter_status", "passed", [:alpha, :beta]},
            {"Status", "Cancelled", "filter_status", "cancelled", [:cancelled]},
            {"Target", "beta", "filter_target", "beta", [:beta]},
            {"Target", "(no target)", "filter_target", "__none__", [:large, :cancelled]},
            {"Size", "Large", "filter_payload", "large", [:large]},
            {"Protocol", "https", "filter_protocol", "https", [:beta]}
          ] do
        session = conn |> visit(@page) |> within(@form, &select(&1, label, option: option))

        assert rows(session) == ids(r, expected), "#{label}: #{option}"
        assert_url(session, @page, query_params: %{key => value})
      end

      session = conn |> visit(@page) |> within(@form, &fill_in(&1, "Run ID", with: r.large.id))

      assert rows(session) == ids(r, [:large])
      assert_url(session, @page, query_params: %{"filter_run_id" => r.large.id})
    end

    test "fields combine", %{conn: conn, runs: r} do
      session =
        conn
        |> visit(@page)
        |> within(@form, &select(&1, "Status", option: "Passed"))
        |> within(@form, &select(&1, "Protocol", option: "http"))

      assert rows(session) == ids(r, [:alpha])

      assert_url(session, @page,
        query_params: %{"filter_status" => "passed", "filter_protocol" => "http"}
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{conn: conn, runs: r} do
      session =
        visit(conn, @page <> "?filter_status=passed&filter_protocol=http&filter_target=alpha")

      assert rows(session) == ids(r, [:alpha])

      session
      |> assert_has(~s(#{@form} select[name="filters[status]"] option[selected]), text: "Passed")
      |> assert_has(~s(#{@form} select[name="filters[protocol]"] option[selected]), text: "http")
      |> assert_has(~s(#{@form} select[name="filters[target]"] option[selected]), text: "alpha")
    end

    test "Clear brings every row back and drops the params", %{conn: conn, runs: r} do
      session =
        conn
        |> visit(@page <> "?filter_status=passed&filter_payload=small&time_range=1440")
        |> click_button(~s(#{@form} [aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(r, [:alpha, :beta, :large, :cancelled])
      assert_url(session, @page, query_params: %{"time_range" => "1440"})
    end
  end

  describe "pagination" do
    # Twenty-six https runs push the oldest one onto page 2. The http runs
    # around them are what the filter takes out.
    setup do
      create_run(protocol: "http")
      https = for _ <- 1..26, do: create_run(protocol: "https")
      create_run(protocol: "http")

      {:ok, https: Enum.reverse(https)}
    end

    test "page 2 keeps the filter, survives a reload, and a filter change drops it", %{
      conn: conn,
      https: https
    } do
      session =
        conn
        |> visit(@page)
        |> within(@form, &select(&1, "Protocol", option: "https"))
        |> click_button("Next")

      assert rows(session) == [List.last(https).id]
      assert_has(session, "span", text: "Page 2")

      on_page_2 = %{"filter_protocol" => "https", "page" => "2"}
      assert_url(session, @page, query_params: on_page_2)

      # The page is in the URL, so a reload lands on it.
      reloaded = visit(conn, @page <> "?" <> URI.encode_query(on_page_2))
      assert rows(reloaded) == [List.last(https).id]
      assert_has(reloaded, "span", text: "Page 2")

      # Previous goes back to page 1, which is the default and so no param.
      reloaded
      |> click_button("Previous")
      |> assert_url(@page, query_params: %{"filter_protocol" => "https"})

      # Any change that re-queries from the top drops it again.
      session = within(session, @form, &select(&1, "Size", option: "Small"))
      assert rows(session) == Enum.map(Enum.take(https, 25), & &1.id)

      assert_url(session, @page,
        query_params: %{"filter_protocol" => "https", "filter_payload" => "small"}
      )

      session
      |> click_button("Next")
      |> click_button(~s(#{@form} [aria-label="Clear Filters"]), "Clear")
      |> assert_url(@page, query_params: %{})
    end

    # With the trend charts open, a patch that changes nothing but the page
    # is not a first load, so the page change alone has to reload the rows.
    test "the pager works with the trend charts open", %{conn: conn, https: https} do
      session =
        conn
        |> visit(@page <> "?filter_protocol=https&trends_collapsed=false")
        |> click_button("Next")

      assert rows(session) == [List.last(https).id]

      assert_url(session, @page,
        query_params: %{
          "filter_protocol" => "https",
          "trends_collapsed" => "false",
          "page" => "2"
        }
      )
    end

    test "a tab switch and a time range change drop the page", %{conn: conn} do
      conn
      |> visit(@page <> "?page=2")
      |> click_button("[data-tab-item]", "System Tests")
      |> assert_url(@page, query_params: %{"tab" => "system"})

      conn
      |> visit(@page <> "?page=2")
      |> within(@form, &select(&1, "Time Range", option: "Last 24 hours"))
      |> assert_url(@page, query_params: %{"time_range" => "1440"})

      # A custom range fills its dates in from the clock, so only the page's
      # absence is pinned.
      %{current_path: path} =
        conn
        |> visit(@page <> "?page=2")
        |> within(@form, &select(&1, "Time Range", option: "Custom"))
        |> settle_path()

      query = URI.decode_query(URI.parse(path).query || "")
      assert query["time_range"] == "custom"
      refute Map.has_key?(query, "page")
    end

    test "a page past the end shows the last page", %{conn: conn, https: https} do
      session = visit(conn, @page <> "?filter_protocol=https&page=9")

      assert rows(session) == [List.last(https).id]
      assert_has(session, "span", text: "Page 2")

      # The clamped page is what a later patch carries, not the 9.
      session
      |> click_button("Collapse runs filters")
      |> assert_url(@page,
        query_params: %{
          "filter_protocol" => "https",
          "filters_collapsed" => "true",
          "page" => "2"
        }
      )
    end

    test "a run from page 1 that starts or finishes stays off page 2", %{
      conn: conn,
      https: https
    } do
      # Reached with Next rather than a deep link, so it reads the same
      # whichever way the page is kept.
      session = conn |> visit(@page <> "?filter_protocol=https") |> click_button("Next")
      oldest = List.last(https).id
      assert rows(session) == [oldest]

      newest = hd(https)
      TestRun.start!(newest, actor: @actor)
      deliver(session, {:run_started, newest.id})
      assert rows(session) == [oldest]

      TestRun.complete!(
        newest.id,
        %{status: :passed, finished_at: DateTime.utc_now(), total_tests: 1},
        actor: @actor
      )

      deliver(session, {:run_completed, newest.id})
      assert rows(session) == [oldest]

      # A run that IS on this page still updates in place.
      TestRun.start!(List.last(https), actor: @actor)
      deliver(session, {:run_started, oldest})
      assert rows(session) == [oldest]
      assert_has(session, "#run-#{oldest}", text: "running")
    end
  end

  describe "live runs" do
    test "a created run is listed only when it matches the filter", %{conn: conn} do
      existing = create_run(protocol: "https")
      session = visit(conn, @page <> "?filter_protocol=https")
      assert rows(session) == [existing.id]

      other = create_run(protocol: "http")
      deliver(session, {:run_created, other.id})
      assert rows(session) == [existing.id]

      matching = create_run(protocol: "https")
      deliver(session, {:run_created, matching.id})
      assert rows(session) == [matching.id, existing.id]

      assert_url(session, @page, query_params: %{"filter_protocol" => "https"})
    end
  end

  defp create_run(opts) do
    target = Keyword.get(opts, :target)

    run =
      TestRun.create!(
        %{
          type: :load,
          protocol: Keyword.fetch!(opts, :protocol),
          payload: Keyword.get(opts, :payload, "small"),
          config: if(target, do: %{"target_snapshot" => %{"name" => target}}, else: %{}),
          trigger: :manual
        },
        actor: @actor
      )

    case Keyword.get(opts, :status, :pending) do
      :pending ->
        run

      :cancelled ->
        TestRun.cancel!(run, actor: @actor)

      status ->
        run = TestRun.start!(run, actor: @actor)

        TestRun.complete!(
          run.id,
          %{status: status, finished_at: DateTime.utc_now(), total_tests: 1},
          actor: @actor
        )
    end
  end

  defp deliver(%PhoenixTest.Live{view: view}, message) do
    send(view.pid, message)
    Phoenix.LiveViewTest.render(view)
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(runs, keys), do: Enum.map(keys, &Map.fetch!(runs, &1).id)
end
