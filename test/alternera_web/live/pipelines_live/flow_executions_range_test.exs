defmodule AlterneraWeb.PipelinesLive.FlowExecutionsRangeTest do
  @moduledoc """
  The flow's Executions mode (`FlowExecutions`, `FlowExecutionsPanel`): the
  time range and the pages of the list, `?pipeline_tab=`, Save as test, and
  Connect, which saves the bond with a copy that outlives the traffic.

  The list, the preview and the details column are in `FlowExecutionsTest`;
  the two files share `AlterneraWeb.FlowExecutionsHelpers` and run side by
  side.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.FlowExecutionsHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Licensing
  alias Alternera.Repo
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.WorkbenchLive

  setup :setup_flow_executions

  describe "the time range" do
    # `older` sits at yesterday's noon (UTC, the test user's zone), the middle
    # of the day the ‹ arrow steps to. A fixed 30 hours back left it in the
    # day before yesterday whenever the suite ran before 06:00 UTC.
    setup %{tenant: tenant, pipeline: pipeline} do
      today = record(tenant, pipeline, exchange(tenant, "/today"))
      older = record(tenant, pipeline, exchange(tenant, "/older"))
      noon = DateTime.new!(Date.add(Date.utc_today(), -1), ~T[12:00:00])
      backdate(tenant, older, DateTime.diff(DateTime.utc_now(), noon, :hour))
      {:ok, today: today, older: older}
    end

    test "Today by default: yesterday's execution is out",
         %{conn: conn, pipeline: pipeline, today: today} do
      view = executions(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-execution-#{today.id}")
      assert listed(view) == 1
      assert has_element?(view, "#pipeline-flow-executions-range option[selected]", "Today")
    end

    test "a range picked reads the list again and goes in the address, keeping the rest",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=vertical")
      view |> element("#pipeline-flow-mode-executions") |> render_click()
      assert_patch(view)

      pick_range(view, "4320")

      query = query_of(view)
      assert query =~ "time_range=4320"
      assert query =~ "pipeline_layout=vertical"
      assert listed(view) == 2
    end

    test "a load with time_range reads it, on the tab it lands on",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?time_range=4320")

      assert flow(view).details_tab == :configuration
      view |> element("#pipeline-flow-mode-executions") |> render_click()

      assert listed(view) == 2
      assert has_element?(view, "#pipeline-flow-executions-range option[selected]", "Last 3 days")
    end

    test "invalid values fall back to the default", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} =
        live(
          conn,
          ~p"/pipelines/#{pipeline}/flow?time_range=bogus&time_at=nope&pipelines_exec_page=x"
        )

      view |> element("#pipeline-flow-mode-executions") |> render_click()

      assert flow(view).executions_window.range == :today
      assert flow(view).executions_window.anchor == nil
      assert listed(view) == 1
    end

    test "the ‹ arrow steps to the day before and keeps it in time_at",
         %{conn: conn, pipeline: pipeline, today: today} do
      view = executions(conn, pipeline)

      view
      |> element("#pipeline-flow-executions-filter button[title='Previous period']")
      |> render_click()

      assert query_of(view) =~ "time_at="
      assert %Date{} = flow(view).executions_window.anchor
      refute has_element?(view, "#pipeline-flow-execution-#{today.id}")
    end

    test "custom dates list their window, and wrong ones say so",
         %{conn: conn, pipeline: pipeline, older: older, tenant: tenant} do
      view = executions(conn, pipeline)
      pick_range(view, "custom")

      assert has_element?(view, "#pipeline-flow-executions-date-from")
      assert_patch(view)

      yesterday = Date.add(Date.utc_today(), -1)
      from = "#{yesterday}T00:00"
      to = "#{yesterday}T23:59"

      render_change(view, "flow_execution_dates", %{"date_from" => to, "date_to" => from})
      assert has_element?(view, "#pipeline-flow-executions-filter", "must be before")

      render_change(view, "flow_execution_dates", %{"date_from" => from, "date_to" => to})
      assert has_element?(view, "#pipeline-flow-execution-#{listed_id(tenant, older)}")
      assert listed(view) == 1

      query = query_of(view)
      assert query =~ "time_range=custom"
      assert query =~ "date_from="
    end

    test "a pick the range no longer lists gives way to the first row it does",
         %{conn: conn, pipeline: pipeline, today: today} do
      view = conn |> executions(pipeline) |> pick(today)
      render_click(view, "flow_execution_step", %{"dir" => "-1"})

      refute has_element?(view, "#pipeline-flow-execution-#{today.id}")
      refute flow(view).executions.picked == today.exchange_id
      assert [%{exchange_id: first} | _] = flow(view).executions.rows
      assert flow(view).executions.picked == first
    end

    test "Refresh shows what was recorded since, and keeps the window and the pick",
         %{conn: conn, tenant: tenant, pipeline: pipeline, today: today} do
      view = executions(conn, pipeline)
      window = flow(view).executions_window
      assert flow(view).executions.picked == today.exchange_id

      newer = record(tenant, pipeline, exchange(tenant, "/newer"))
      refute has_element?(view, "#pipeline-flow-execution-#{newer.id}")

      refresh(view)

      assert has_element?(view, "#pipeline-flow-execution-#{newer.id}")
      assert flow(view).executions_window == window
      assert flow(view).executions.picked == today.exchange_id
      assert flow(view).preview.exchange_id == today.exchange_id
    end

    test "Refresh moves a last-minutes range on to now",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      view = executions(conn, pipeline)
      pick_range(view, "60")
      assert_patch(view)

      newer = record(tenant, pipeline, exchange(tenant, "/newer"))
      refresh(view)

      assert has_element?(view, "#pipeline-flow-execution-#{newer.id}")
      assert flow(view).executions_window.range == 60
    end

    test "Refresh leaves an earlier window where it is",
         %{conn: conn, tenant: tenant, pipeline: pipeline, older: older} do
      view = executions(conn, pipeline)
      render_click(view, "flow_execution_step", %{"dir" => "-1"})
      assert_patch(view)
      anchor = flow(view).executions_window.anchor
      assert anchor

      newer = record(tenant, pipeline, exchange(tenant, "/newer"))
      refresh(view)

      assert flow(view).executions_window.anchor == anchor
      assert has_element?(view, "#pipeline-flow-execution-#{listed_id(tenant, older)}")
      refute has_element?(view, "#pipeline-flow-execution-#{newer.id}")
    end

    test "Refresh is off while the custom dates do not read",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} =
        live(
          conn,
          ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&time_range=custom&date_from=nope"
        )

      assert has_element?(view, "#pipeline-flow-executions-refresh[disabled]")
    end

    test "Refresh works in a Workbench tab, on the tab's own component",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})
      view |> element("[id$='-mode-executions']") |> render_click()

      newer = record(tenant, pipeline, exchange(tenant, "/newer"))
      refute has_element?(view, "[id$='-execution-#{newer.id}']")

      view |> element("[id$='-executions-refresh']") |> render_click()

      assert has_element?(view, "[id$='-execution-#{newer.id}']")
      refute_patched(view)
    end

    test "a Workbench tab opens on the page's range and offers its own back",
         %{conn: conn, pipeline: pipeline} do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/monitor?time_range=4320",
        "stored" => nil
      })

      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})

      view |> element("[id$='-mode-executions']") |> render_click()

      assert has_element?(view, "[id$='-executions-range'] option[selected]", "Last 3 days")
      assert has_element?(view, ~s|[data-time-window*='"time_range":"4320"']|)
    end

    test "a Workbench tab keeps the range in its state and patches nothing",
         %{conn: conn, pipeline: pipeline} do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})

      view |> element("[id$='-mode-executions']") |> render_click()
      view |> element("[id$='-executions-range']") |> render_change(%{"time_range" => "4320"})

      assert has_element?(view, "[id$='-executions-range'] option[selected]", "Last 3 days")
      refute_patched(view)
    end
  end

  describe "the pages" do
    setup %{tenant: tenant, pipeline: pipeline} do
      shared = exchange(tenant)
      ids = for _ <- 1..45, do: record(tenant, pipeline, shared).id
      {:ok, ids: Enum.sort(ids, :desc), shared: shared}
    end

    defp pager(view, label) do
      view |> element("#pipeline-flow-executions-pager button", label) |> render_click()
      view
    end

    test "Next and Previous walk the list and the address follows",
         %{conn: conn, pipeline: pipeline, ids: ids} do
      view = conn |> executions(pipeline) |> pager("Next")

      assert query_of(view) =~ "pipelines_exec_page=2"
      assert has_element?(view, "#pipeline-flow-execution-#{Enum.at(ids, 20)}")
      refute has_element?(view, "#pipeline-flow-execution-#{hd(ids)}")
      assert listed(view) == 20

      pager(view, "Next")
      assert_patch(view)
      assert listed(view) == 5
      refute has_element?(view, "#pipeline-flow-executions-pager button", "Next")

      pager(view, "Previous")
      assert_patch(view)
      pager(view, "Previous")
      refute query_of(view) =~ "pipelines_exec_page"
      assert has_element?(view, "#pipeline-flow-execution-#{hd(ids)}")
    end

    test "a load on a page shows it; past the end shows the last one, and a bad one the first",
         %{conn: conn, pipeline: pipeline, ids: ids} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipelines_exec_page=2")
      view |> element("#pipeline-flow-mode-executions") |> render_click()
      assert has_element?(view, "#pipeline-flow-execution-#{Enum.at(ids, 20)}")

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipelines_exec_page=99999999999999999999999")

      view |> element("#pipeline-flow-mode-executions") |> render_click()
      assert flow(view).executions_window.page == 3
      assert listed(view) == 5
      assert query_of(view) =~ "pipelines_exec_page=3"

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipelines_exec_page=-2")
      view |> element("#pipeline-flow-mode-executions") |> render_click()
      assert flow(view).executions_window.page == 1
    end

    test "Refresh keeps the page, and the rows move down it",
         %{conn: conn, tenant: tenant, pipeline: pipeline, ids: ids, shared: shared} do
      view = conn |> executions(pipeline) |> pager("Next")
      assert_patch(view)

      record(tenant, pipeline, shared)
      refresh(view)

      assert flow(view).executions_window.page == 2
      assert has_element?(view, "#pipeline-flow-execution-#{Enum.at(ids, 19)}")
      assert flow(view).executions.picked == shared.id
    end

    test "a changed range goes back to page 1", %{conn: conn, pipeline: pipeline} do
      view = conn |> executions(pipeline) |> pager("Next")
      assert_patch(view)

      pick_range(view, "4320")

      refute query_of(view) =~ "pipelines_exec_page"
      assert flow(view).executions_window.page == 1
    end

    test "a page change keeps the pick and the preview, and the pinned row shows",
         %{conn: conn, tenant: tenant, pipeline: pipeline, ids: ids} do
      old = exchange(tenant, "/old")
      pipeline = connected(tenant, pipeline, old)

      view = conn |> executions(pipeline)
      view |> element("#pipeline-flow-execution-pick-#{hd(ids)}") |> render_click()
      before = flow(view).preview.exchange_id

      pager(view, "Next")

      assert flow(view).preview.exchange_id == before
      assert flow(view).executions.picked == before
      assert has_element?(view, "#pipeline-flow-execution-pinned", "Connected")
    end
  end

  describe "?pipeline_tab=" do
    # The render before the socket connects builds no flow, only its
    # loading line; the connected mount's first render has the tab.
    test "a load opens each tab, the first connected render included",
         %{conn: conn, pipeline: pipeline} do
      for tab <- ~w(tests executions history) do
        path = ~p"/pipelines/#{pipeline}/flow?pipeline_tab=#{tab}"
        selector = "#pipeline-flow-mode-#{tab}[aria-checked='true']"

        assert conn
               |> get(path)
               |> html_response(200)
               |> LazyHTML.from_document()
               |> LazyHTML.query("#pipeline-flow-loading")
               |> Enum.count() == 1

        {:ok, view, html} = live(conn, path)

        assert html
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(selector)
               |> Enum.count() == 1

        assert has_element?(view, selector)
        assert flow(view).details_tab == String.to_existing_atom(tab)
        refute_patched(view)
      end
    end

    test "Executions reads with the window beside it",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      old = record(tenant, pipeline, exchange(tenant))
      backdate(tenant, old, 48)
      today = record(tenant, pipeline, exchange(tenant))

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&time_range=4320")

      assert listed(view) == 2
      assert today.id != old.id
      assert flow(view).executions_window.range == 4320
    end

    test "an unknown value shows Configuration and leaves the address",
         %{conn: conn, pipeline: pipeline} do
      for tab <- ["nonsense", "configuration"] do
        {:ok, view, _html} =
          live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=#{tab}&pipeline_layout=vertical")

        assert flow(view).details_tab == :configuration
        assert address(view) == ~p"/pipelines/#{pipeline}/flow?pipeline_layout=vertical"
      end
    end

    test "a click patches the tab in beside the other parameters, Configuration drops it",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=vertical&time_range=4320")

      view |> element("#pipeline-flow-mode-executions") |> render_click()
      query = URI.decode_query(query_of(view))

      assert query == %{
               "pipeline_layout" => "vertical",
               "time_range" => "4320",
               "pipeline_tab" => "executions"
             }

      view
      |> element("#pipeline-flow-mode button[phx-value-tab='configuration']")
      |> render_click()

      refute query_of(view) =~ "pipeline_tab"
      assert flow(view).details_tab == :configuration
      refute_patched(view)
    end

    test "a page past the end is put right in the address with the tab",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      record(tenant, pipeline, exchange(tenant))

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&pipelines_exec_page=9")

      assert URI.parse(address(view)).query == "pipeline_tab=executions"
    end

    test "a new pipeline ignores it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_tab=executions")

      assert flow(view).details_tab == :configuration
      assert address(view) == ~p"/pipelines/new/flow"
    end

    test "an earlier revision has History, not Tests or Executions",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 101},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id, authorize?: false)

      for tab <- ~w(tests executions) do
        {:ok, view, _html} =
          live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1&pipeline_tab=#{tab}")

        assert flow(view).details_tab == :configuration
        assert address(view) == ~p"/pipelines/#{pipeline}/flow?revision=1"
      end

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1&pipeline_tab=history")

      assert flow(view).details_tab == :history
    end

    test "History without its feature shows Configuration", %{conn: conn, pipeline: pipeline} do
      Licensing.put_test_override(:features, %{version_history: false})

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=history")

      assert flow(view).details_tab == :configuration
      assert address(view) == ~p"/pipelines/#{pipeline}/flow"
    end

    test "keeps the exchange the page opened on", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      shared = exchange(tenant)
      record(tenant, pipeline, shared)

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&exchange=#{shared.id}")

      assert flow(view).details_tab == :executions
      assert flow(view).preview.exchange.id == shared.id
      refute_patched(view)
    end
  end

  describe "Save as test" do
    test "saves a test from the execution's exchange and shows it in Tests",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      recorded =
        exchange(tenant, "/parts/7", 200, %{
          direction: :reverse,
          upstream: "called",
          applied_pipeline_ids: [pipeline.id]
        })

      execution = record(tenant, pipeline, recorded)

      view = conn |> executions(pipeline) |> pick(execution)
      view |> element("#pipeline-flow-execution-save-test") |> render_click()

      assert flow(view).details_tab == :tests
      assert [test] = flow(view).tests.list
      assert flow(view).tests.selected == test.id
      assert has_element?(view, "#pipeline-flow-tests-notice", "Saved test")
      assert has_element?(view, "#pipeline-flow-test-#{test.id}", "GET /parts/7")
    end

    test "a refusal stays on Executions and says why",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      # A request the pipeline does not match (another host): it neither
      # ran nor would run on it, so there is nothing to test. An exchange it
      # matches but never ran on saves a request test instead.
      other = exchange(tenant, "/parts/8", 200, %{url: "https://elsewhere.example.test/parts/8"})
      execution = record(tenant, pipeline, other)
      view = conn |> executions(pipeline) |> pick(execution)

      view |> element("#pipeline-flow-execution-save-test") |> render_click()

      assert flow(view).details_tab == :executions
      assert {:error, _message} = flow(view).edit_notice
    end
  end

  describe "Connect" do
    test "writes at once: no new revision, and the copy keeps the executions",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      linked = exchange(tenant)
      execution = record(tenant, pipeline, linked)

      view = conn |> executions(pipeline) |> pick(execution)
      connect(view)

      saved = stored(tenant, pipeline)
      assert saved.source_exchange_id == linked.id
      assert saved.revision == pipeline.revision

      assert [%{"id" => id}] = saved.linked_exchange_snapshot["executions"]
      assert id == execution.id

      assert has_element?(view, "#pipeline-flow-edit-inline-notice", "Connected.")
      assert has_element?(view, "#pipeline-flow-execution-connected", "Connected")
      assert has_element?(view, "#pipeline-flow-execution-#{execution.id}", "connected")
      refute has_element?(view, "#pipeline-flow-execution-connect")

      # The preview follows the connected exchange (Executions has no
      # exchange selector: Configuration's shows it).
      assert flow(view).preview_choice == :source
      assert flow(view).preview.exchange_id == linked.id

      assert FlowState.linked_exchange_id(flow(view)) == linked.id
    end

    test "the connected row still previews after the traffic is deleted",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      linked = exchange(tenant)
      execution = record(tenant, pipeline, linked)

      conn |> executions(pipeline) |> pick(execution) |> connect()
      delete_traffic(tenant, linked)

      view = executions(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-execution-pinned", "Connected")
      view |> element("#pipeline-flow-execution-pick-pinned") |> render_click()

      assert has_element?(view, "#pipeline-flow-execution-pinned[aria-current='true']")
      assert has_element?(view, "#pipeline-flow-execution-connected", "From the copy of")
      assert has_element?(view, "#pipeline-flow-execution-details", "GET /items")
      assert has_element?(view, ~s|[data-flow-node="before/0"] .alternera-pill|, "applied")

      assert [%{"path" => "before/0"}] = FlowState.recorded_steps(flow(view))
    end

    test "a gone exchange offers no Connect", %{conn: conn, tenant: tenant, pipeline: pipeline} do
      gone = exchange(tenant)
      execution = record(tenant, pipeline, gone)

      Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", [
        Ecto.UUID.dump!(tenant.id),
        Ecto.UUID.dump!(gone.id)
      ])

      view = conn |> executions(pipeline) |> pick(execution)

      refute has_element?(view, "#pipeline-flow-execution-connect")
      assert has_element?(view, "#pipeline-flow-execution-not-connectable")
    end

    test "a read-only member gets no Connect, and a request by hand writes nothing",
         %{tenant: tenant, pipeline: pipeline} do
      linked = exchange(tenant)
      execution = record(tenant, pipeline, linked)
      viewer = Alternera.MaskingFixtures.member(%{id: tenant.id}, "log_viewer")

      view = build_conn() |> log_in_user(viewer) |> executions(pipeline) |> pick(execution)

      refute has_element?(view, "#pipeline-flow-execution-connect")

      render_hook(view, "flow_execution_connect", %{"exchange" => linked.id})
      assert stored(tenant, pipeline).source_exchange_id == nil
    end

    test "with a draft it goes in the draft, and only Save writes it",
         %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
      linked = exchange(tenant)
      execution = record(tenant, pipeline, linked)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      render_hook(view, "select_node", %{"path" => "pipeline"})

      view
      |> element("#pipeline-flow-pipeline-form")
      |> render_change(%{
        "_target" => ["pipeline", "name"],
        "pipeline" => %{"name" => "In draft"}
      })

      view |> element("#pipeline-flow-mode-executions") |> render_click()
      pick(view, execution)
      connect(view)

      assert has_element?(view, "#pipeline-flow-edit-inline-notice", "Connected in your draft")
      assert has_element?(view, "#pipeline-flow-execution-connected", "Connected")
      refute has_element?(view, "#pipeline-flow-edit-bar")

      assert key
             |> Sessions.lookup()
             |> Session.snapshot()
             |> get_in([:document, "source_exchange_id"]) ==
               linked.id

      assert stored(tenant, pipeline).source_exchange_id == nil

      view |> element("button[phx-value-tab='configuration']") |> render_click()
      view |> element("#pipeline-flow-edit-save") |> render_click()

      assert stored(tenant, pipeline).source_exchange_id == linked.id
    end
  end
end
