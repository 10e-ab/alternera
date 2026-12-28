defmodule AlterneraWeb.WorkbenchReplayItemTest do
  @moduledoc """
  Replay as a Workbench tab (`Workbench.ReplayItem`): what each key opens and
  refuses, what survives another tab being selected (the edits, the response,
  a result that came meanwhile), a reload, two tabs of a kind in two panes,
  Show on the flow, and the pages' ways in.

  As in `workbench_live_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  use AlterneraWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Changes.ClearCacheAfterChange
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Repo
  alias Alternera.SettingsCache
  alias AlterneraWeb.Components.ReplayModal
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ReplayItem
  alias AlterneraWeb.WorkbenchLive

  @bearer "Bearer wb-replay-sekrit"

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)
    raise_module_level(ReplayModal, :warning)

    tenant =
      create_tenant(%{
        name: "WB replay #{System.unique_integer([:positive])}",
        mask_headers: ["authorization"],
        mask_query_params: ["token"]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    exchange =
      create_http_exchange(tenant, %{
        method: "GET",
        url: "https://wbreplay.example.test/v1/parts?token=tok-1",
        request_headers: %{"Authorization" => @bearer, "X-Visible" => "shown-header"},
        query_params: %{"token" => "tok-1"}
      })

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin, exchange: exchange}
  end

  defp pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Replayed #{System.unique_integer([:positive])}",
          host_pattern: "wbreplay.example.test",
          priority: 100,
          enabled: true,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # The pipeline keeps a copy of an exchange no longer stored.
  defp keep_copy(pipeline) do
    id = Uniq.UUID.uuid7()

    copy =
      ExchangeSnapshot.build_for_pipeline(%{
        id: id,
        method: "GET",
        url: "https://wbreplay.example.test/v1/parts",
        status_code: 200,
        requested_at: DateTime.utc_now(),
        request_headers: %{},
        response_headers: %{},
        request_text_body: nil,
        request_storage_type: nil
      })

    Repo.query!(
      "UPDATE pipelines SET source_exchange_id = $1, linked_exchange_snapshot = $2, " <>
        "linked_exchange_snapshot_at = now() WHERE id = $3",
      [Ecto.UUID.dump!(id), copy, Ecto.UUID.dump!(pipeline.id)]
    )

    id
  end

  defp update_component(view, key, assigns) do
    Phoenix.LiveView.send_update(
      view.pid,
      ReplayModal,
      [id: component(key), embedded: key] ++ assigns
    )

    render(view)
  end

  defp record(tenant, pipeline, exchange) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      pipeline_revision: pipeline.revision,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      summary: %{"steps" => []},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/monitor?monitor_tab=http",
      "stored" => nil
    })

    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  defp key(exchange), do: ReplayItem.key_for(%{exchange_id: exchange.id})

  defp tabs(view), do: :sys.get_state(view.pid).socket.assigns.tabs

  defp tab(view, key), do: tabs(view) |> Map.fetch!(:tabs) |> Enum.find(&(&1.key == key))

  defp tab_keys(view), do: view |> tabs() |> Map.fetch!(:tabs) |> Enum.map(& &1.key)

  defp form(key), do: "##{Workbench.item_dom_id(key)}-replay-form"

  defp component(key), do: Workbench.item_dom_id(key) <> "-replay"

  # Edits arrive with their `_target`, as the browser's phx-change has them.
  defp edit(view, key, fields, target) do
    view
    |> form(form(key), fields)
    |> render_change(%{"_target" => target})
  end

  defp await(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end

  # The test client tells the view it dropped a component, as the browser does.
  defp settle(view) do
    render(view)
    :sys.get_state(view.pid)
    render(view)
  end

  describe "the keys" do
    test "name every ask, and a key says what it opens" do
      exchange = Ecto.UUID.generate()
      pipeline = %{id: Ecto.UUID.generate(), name: "x", revision: 1}

      asks = [
        %{exchange_id: exchange},
        %{exchange_id: exchange, pipeline: pipeline},
        %{
          copy: %{pipeline_id: pipeline.id, exchange_id: exchange, direction: :forward},
          pipeline: pipeline
        },
        %{request: %{method: "GET", url: "https://x/", direction: :forward}, pipeline: pipeline},
        %{exchange_id: exchange, pipeline: Map.put(pipeline, :run_draft, exchange)},
        %{exchange_id: exchange, pipeline: Map.put(pipeline, :through, %{id: exchange})}
      ]

      keys = Enum.map(asks, &ReplayItem.key_for/1)

      assert keys == [
               "replay:#{exchange}",
               "replay:#{exchange}?pipeline=#{pipeline.id}",
               "replay:copy:#{exchange}?pipeline=#{pipeline.id}",
               "replay:new?pipeline=#{pipeline.id}",
               "replay:#{exchange}?pipeline=#{pipeline.id}&run_draft=#{exchange}",
               "replay:#{exchange}?pipeline=#{pipeline.id}&through=#{exchange}"
             ]

      for key <- keys, do: assert({:ok, {ReplayItem, _id}} = Workbench.parse_key(key))
    end

    test "refuse what names nothing" do
      for key <- [
            "replay:nope",
            "replay:new",
            "replay:copy:#{Ecto.UUID.generate()}",
            "replay:#{Ecto.UUID.generate()}?pipeline=nope",
            "replay:#{Ecto.UUID.generate()}?pipeline=#{Ecto.UUID.generate()}&run_draft=nope",
            "replay:#{Ecto.UUID.generate()}?pipeline=#{Ecto.UUID.generate()}&through=nope",
            "replay:#{Ecto.UUID.generate()}&run_draft=#{Ecto.UUID.generate()}"
          ] do
        assert Workbench.parse_key(key) == :error
      end
    end
  end

  describe "opening" do
    test "an exchange: its label, its heading and its form, masked", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      html = open(view, key(ctx.exchange))

      assert tab_keys(view) == [key(ctx.exchange)]
      assert has_element?(view, "#workbench-tab-0-select", "Replay · GET /v1/parts")

      assert has_element?(
               view,
               "#workbench-modal-title",
               "Replay · GET https://wbreplay.example.test/v1/parts"
             )

      assert has_element?(view, form(key(ctx.exchange)))
      # In the tab: no dialog of its own.
      refute has_element?(view, "[id$='-replay-dialog']")
      assert has_element?(view, "#workbench-close")
      assert html =~ "shown-header"
      refute render(view) =~ @bearer
      refute render(view) =~ "tok-1"
      # The frame of any viewer: alone it is centred, not pinned.
      refute tabs(view).pinned?
      assert has_element?(view, "[data-replay-fill]")
    end

    test "an exchange from a pipeline names the pipeline and where it came from",
         %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant, %{name: "Named here"})
      view = mount_workbench(conn)

      replay_key = "replay:#{ctx.exchange.id}?pipeline=#{pipeline.id}"
      open(view, replay_key)

      assert has_element?(view, "#p0-replay-pipeline-pill", "Named here")
      assert has_element?(view, "#p0-replay-pipeline-source", "from execution of")
      assert has_element?(view, "#p0-replay-pipeline-callout", "Runs saved revision")
      assert tab(view, replay_key).state.pipeline.revision == pipeline.revision
    end

    test "a save elsewhere moves the revision it names", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant, %{name: "Saved elsewhere"})
      view = mount_workbench(conn)
      replay_key = "replay:#{ctx.exchange.id}?pipeline=#{pipeline.id}"
      open(view, replay_key)

      callout = "#p0-replay-pipeline-callout"
      assert has_element?(view, callout, "Runs saved revision #{pipeline.revision}.")

      saved =
        pipeline
        |> Ash.Changeset.for_update(:update, %{priority: 7}, authorize?: false)
        |> Ash.update!(tenant: ctx.tenant.id)

      assert saved.revision > pipeline.revision
      await(fn -> has_element?(view, callout, "Runs saved revision #{saved.revision}.") end)
      assert tab(view, replay_key).state.pipeline.revision == saved.revision
    end

    test "a stored copy of a gone exchange says so", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant)
      gone = keep_copy(pipeline)

      view = mount_workbench(conn)
      replay_key = "replay:copy:#{gone}?pipeline=#{pipeline.id}"
      open(view, replay_key)

      assert has_element?(view, "#workbench-tab-0-select", "Replay · GET /v1/parts")
      assert has_element?(view, "#p0-replay-pipeline-source", "from the stored copy of")
      assert has_element?(view, form(replay_key))
    end

    test "a new request starts from the pipeline, under its name", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant, %{name: "Fresh"})
      view = mount_workbench(conn)
      replay_key = "replay:new?pipeline=#{pipeline.id}"
      open(view, replay_key)

      assert has_element?(view, "#workbench-tab-0-select", "New request · Fresh")
      assert has_element?(view, "#{form(replay_key)} input[name='url']")
      assert render(view) =~ "https://wbreplay.example.test/"
      refute has_element?(view, "#p0-replay-pipeline-source")
    end

    test "a second open of the same thing selects its tab", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.exchange))
      open(view, key(ctx.exchange))

      assert tab_keys(view) == [key(ctx.exchange)]
    end
  end

  describe "refusals, logged" do
    test "a role that may not replay opens nothing", %{conn: conn} = ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
      view = conn |> log_in_user(viewer) |> mount_workbench()

      log = capture_log(fn -> open(view, key(ctx.exchange)) end)

      assert log =~ "Could not open"
      assert log =~ "may not replay"
      assert tab_keys(view) == []
    end

    test "an exchange of another tenant, a private pipeline and a copy not kept",
         %{conn: conn} = ctx do
      foreign = create_http_exchange(create_tenant(), %{url: "https://other.example.test/x"})
      private = pipeline(ctx.tenant, %{private: true})
      plain = pipeline(ctx.tenant)

      view = mount_workbench(conn)

      log =
        capture_log(fn ->
          open(view, key(foreign))
          open(view, "replay:copy:#{ctx.exchange.id}?pipeline=#{plain.id}")
          open(view, "replay:new?pipeline=#{private.id}")
        end)

      assert log =~ "not readable in tenant #{ctx.tenant.id}"
      assert log =~ "keeps no copy"
      assert log =~ "is private"
      assert tab_keys(view) == []
    end
  end

  describe "another tab, and back" do
    test "the edited request stays", %{conn: conn} = ctx do
      other = create_http_exchange(ctx.tenant, %{url: "https://wbreplay.example.test/other"})
      replay = key(ctx.exchange)

      view = mount_workbench(conn)
      open(view, replay)

      edit(
        view,
        replay,
        %{"url" => "https://wbreplay.example.test/edited", "method" => "POST"},
        ["url"]
      )

      open(view, "exchange:#{other.id}")
      refute has_element?(view, form(replay))
      settle(view)

      render_hook(view, "select", %{"key" => replay})

      assert has_element?(
               view,
               "#{form(replay)} input[name='url'][value='https://wbreplay.example.test/edited']"
             )

      assert has_element?(view, "#{form(replay)} option[value='POST'][selected]")
    end

    test "minimising and restoring keeps it too", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)
      edit(view, replay, %{"url" => "https://wbreplay.example.test/kept"}, ["url"])

      render_hook(view, "minimise", %{})
      settle(view)
      render_hook(view, "restore", %{})

      assert has_element?(
               view,
               "#{form(replay)} input[name='url'][value='https://wbreplay.example.test/kept']"
             )
    end

    test "a result that came while another tab was shown is there on the way back",
         %{conn: conn} = ctx do
      other = create_http_exchange(ctx.tenant, %{url: "https://wbreplay.example.test/other"})
      replay = key(ctx.exchange)

      view = mount_workbench(conn)
      open(view, replay)
      open(view, "exchange:#{other.id}")
      settle(view)

      # What the tab holds with a send under way.
      ref = make_ref()
      session = tab(view, replay).state.session

      session =
        Map.merge(session, %{
          sending: true,
          replay_summary: %{mode: "proxy", recorded: true, reverse: false},
          tasks: %{send_replay: {ref, self()}}
        })

      send(view.pid, {:workbench_item, replay, {ReplayModal, :kept, session}})

      response = %{status: 418, headers: [{"x-seen", "yes"}], body: "teapot", time_us: 10}

      send(
        view.pid,
        {:workbench_item, replay,
         {ReplayModal, :finished, :send_replay, ref, {:ok, {:ok, response}}}}
      )

      render(view)
      assert [{:send_replay, ^ref, _result}] = tab(view, replay).state.inbox

      render_hook(view, "select", %{"key" => replay})
      html = render(view)

      assert html =~ "teapot"
      assert html =~ "x-seen"
      refute html =~ "Sending…"
      assert tab(view, replay).state.inbox == []
    end

    test "a result nothing waits for any more is dropped", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)

      send(
        view.pid,
        {:workbench_item, replay,
         {ReplayModal, :finished, :send_replay, make_ref(),
          {:ok, {:ok, %{status: 200, headers: [], body: "stale", time_us: 1}}}}}
      )

      refute render(view) =~ "stale"
    end

    test "a send refused takes every refusal, and starts nothing", %{conn: conn} = ctx do
      replay = "replay:new?pipeline=#{pipeline(ctx.tenant).id}"
      view = mount_workbench(conn)
      open(view, replay)

      # Refused before it goes anywhere: not one a request can go to.
      edit(view, replay, %{"url" => "https://<host>/"}, ["url"])
      capture_log(fn -> view |> form(form(replay)) |> render_submit() end)

      assert render(view) =~ "Fill in the URL first"
      assert tab(view, replay).state.session.tasks == %{}
    end

    test "a release makes a tab of a private pipeline read again what is live",
         %{conn: conn} = ctx do
      main = pipeline(ctx.tenant)
      line = pipeline(ctx.tenant, %{private: true})
      through = "#{key(ctx.exchange)}?pipeline=#{main.id}&through=#{line.id}"
      view = mount_workbench(conn)
      open(view, through)
      before = tab(view, through).state.pipelines_rev

      ClearCacheAfterChange.announce(ctx.tenant.id)
      await(fn -> tab(view, through).state.pipelines_rev > before end)
    end

    test "a send that fails comes back through the tab", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)

      edit(view, replay, %{"url" => "http://127.0.0.1:1/nothing-listens", "mode" => "direct"}, [
        "url"
      ])

      view |> form(form(replay)) |> render_submit()

      await(fn -> tab(view, replay).state.session.tasks == %{} end)
      render(view)
      session = tab(view, replay).state.session
      refute session.sending
      assert is_binary(session.response_error)
      assert tab(view, replay).state.inbox == []
    end

    test "Cancel kills the running task and says so", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)

      task = spawn(fn -> Process.sleep(:infinity) end)
      monitor = Process.monitor(task)
      update_component(view, replay, sending: true, tasks: %{send_replay: {make_ref(), task}})

      view |> element("#{form(replay)} button[phx-click='cancel_replay']") |> render_click()

      assert_receive {:DOWN, ^monitor, :process, ^task, :killed}
      assert render(view) =~ "Replay cancelled"
      assert tab(view, replay).state.session.tasks == %{}
    end

    test "a viewer who lost the permission finds a peeked value masked again",
         %{conn: conn} = ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "developer")
      refute Alternera.MaskingAccess.unmasked?(viewer, ctx.tenant.id)

      other = create_http_exchange(ctx.tenant, %{url: "https://wbreplay.example.test/other"})
      replay = key(ctx.exchange)

      view = conn |> log_in_user(viewer) |> mount_workbench()
      open(view, replay)
      open(view, "exchange:#{other.id}")
      settle(view)

      # What the tab held when the viewer still could look.
      session = tab(view, replay).state.session

      headers =
        Enum.map(session.headers, fn row ->
          if row.key == "Authorization",
            do: Map.merge(row, %{masked: false, peeked: true}),
            else: row
        end)

      send(
        view.pid,
        {:workbench_item, replay,
         {ReplayModal, :kept, Map.merge(session, %{headers: headers, masking_permitted: true})}}
      )

      render(view)
      render_hook(view, "select", %{"key" => replay})

      refute render(view) =~ @bearer
      assert render(view) =~ "shown-header"
    end
  end

  describe "a reload" do
    test "keeps the key, and comes back on the request as opened", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant)
      replay = "replay:#{ctx.exchange.id}?pipeline=#{pipeline.id}"

      view = mount_workbench(conn)
      open(view, replay)
      assert_push_event(view, "workbench:persist", %{items: [%{key: ^replay}]})

      {:ok, again, _html} = live_isolated(conn, WorkbenchLive, session: %{})

      render_hook(again, "init", %{
        "url" => "http://localhost/monitor",
        "stored" => %{
          "items" => [%{"key" => replay, "tenant_id" => ctx.tenant.id, "pane" => 0}],
          "selected" => replay
        }
      })

      assert tab_keys(again) == [replay]
      assert has_element?(again, form(replay))
      assert has_element?(again, "#p0-replay-pipeline-pill", pipeline.name)
    end
  end

  describe "two panes" do
    test "two replay tabs side by side have ids of their own", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant, %{name: "Both"})
      first = "replay:#{ctx.exchange.id}?pipeline=#{pipeline.id}"
      second = "replay:new?pipeline=#{pipeline.id}"

      view = mount_workbench(conn)
      open(view, first)
      open(view, second)
      render_hook(view, "split", %{"orientation" => "right"})

      assert has_element?(view, "#p0-replay-pipeline-pill")
      assert has_element?(view, "#p1-replay-pipeline-pill")
      assert has_element?(view, form(first))
      assert has_element?(view, form(second))

      ids =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[id]")
        |> LazyHTML.attribute("id")

      assert ids -- Enum.uniq(ids) == []
    end

    test "moving a tab between panes keeps its edits", %{conn: conn} = ctx do
      other = create_http_exchange(ctx.tenant, %{url: "https://wbreplay.example.test/other"})
      replay = key(ctx.exchange)

      view = mount_workbench(conn)
      open(view, "exchange:#{other.id}")
      open(view, replay)
      edit(view, replay, %{"url" => "https://wbreplay.example.test/moved"}, ["url"])
      render_hook(view, "split", %{"orientation" => "right"})
      settle(view)

      assert has_element?(
               view,
               "#{form(replay)} input[name='url'][value='https://wbreplay.example.test/moved']"
             )
    end
  end

  describe "Show on the flow" do
    test "opens the flow on the replay, and the Replay tab stays", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant)
      execution = record(ctx.tenant, pipeline, ctx.exchange)
      replay = "replay:#{ctx.exchange.id}?pipeline=#{pipeline.id}"

      view = mount_workbench(conn)
      open(view, replay)

      update_component(view, replay,
        response: %{status: 200, headers: [], body: "ok", time_us: 1},
        run: {:ran, %{exchange_id: ctx.exchange.id, execution: execution, others: []}}
      )

      # No body: the panel still shows, last in the column.
      assert has_element?(view, ".alternera-replay-sections > div.italic ~ #p0-replay-run-ran")

      update_component(view, replay,
        response_record: ReplayModal.build_response_record(%{body: "ok", headers: []})
      )

      # Under the body.
      assert has_element?(view, "[data-replay-section=body] ~ #p0-replay-run-ran")

      view |> element("#p0-replay-run-show") |> render_click()
      render(view)

      flow = "pipeline-flow:#{pipeline.id}"
      assert Enum.any?(tab_keys(view), &String.starts_with?(&1, flow))
      assert replay in tab_keys(view)
    end
  end

  describe "the layout" do
    defp respond(view, replay, extra \\ []) do
      update_component(
        view,
        replay,
        [
          response: %{status: 200, headers: [{"x-seen", "1"}], body: "ok", time_us: 1},
          response_headers: %{"x-seen" => "1"},
          response_record: ReplayModal.build_response_record(%{body: "ok", headers: []})
        ] ++ extra
      )
    end

    test "the columns are the hook's, with a divider between them", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)

      columns = "##{component(replay)}-columns[phx-hook='ReplayLayout'][data-replay-scope]"
      assert has_element?(view, columns)

      assert has_element?(
               view,
               "#{columns} > [data-replay-request] + [data-replay-resize=column]"
             )
    end

    test "Headers and Body are sections, each with one toggle", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)
      respond(view, replay)

      for name <- ~w(headers body) do
        section = "[data-replay-section=#{name}]"

        assert has_element?(view, "#{section} button[data-section-toggle][aria-expanded=true]")
        assert has_element?(view, "#{section} button .alternera-chevron[data-open]")
        assert has_element?(view, "#{section} [data-fold-body]")
      end

      assert has_element?(
               view,
               "[data-replay-section=headers] button[data-section-toggle]",
               "Headers"
             )

      assert has_element?(view, "[data-replay-section=body] button[data-section-toggle]", "Body")
      assert has_element?(view, "[data-replay-section=headers] [data-kv-list] [id^=copy-all]")
      refute render(view) =~ "Headers:"

      # A handle stands between the two.
      assert has_element?(
               view,
               "[data-replay-section=headers] + [data-replay-resize=section] + [data-replay-section=body]"
             )
    end

    test "with no headers the body lays out alone", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)
      respond(view, replay, response_headers: %{})

      assert has_element?(view, "[data-replay-section=body]")
      refute has_element?(view, "[data-replay-section=headers]")
    end

    test "the run's own row is its section's header", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant)

      execution = record(ctx.tenant, pipeline, ctx.exchange)
      replay = "replay:#{ctx.exchange.id}?pipeline=#{pipeline.id}"
      view = mount_workbench(conn)
      open(view, replay)

      respond(view, replay,
        run: {:ran, %{exchange_id: ctx.exchange.id, execution: execution, others: []}}
      )

      # Folded until the viewer opens it: the row keeps its button.
      assert has_element?(view, "#p0-replay-run-ran[data-replay-section=run][data-collapsed]")

      assert has_element?(
               view,
               "#p0-replay-run-ran button[data-section-toggle][aria-expanded=false]"
             )

      refute has_element?(view, "#p0-replay-run-ran .alternera-chevron[data-open]")
      assert has_element?(view, "#p0-replay-run-show")

      assert has_element?(
               view,
               "#p0-replay-run-ran > div button[data-section-toggle] ~ #p0-replay-run-outcome"
             )

      assert has_element?(view, "#p0-replay-run-steps[data-fold-body]")
      assert has_element?(view, "[data-replay-resize=section] + #p0-replay-run-ran")
    end

    test "a run that is not there stays a plain card", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant)

      replay = "replay:#{ctx.exchange.id}?pipeline=#{pipeline.id}"
      view = mount_workbench(conn)
      open(view, replay)
      respond(view, replay, run: :not_found)

      assert has_element?(view, "#p0-replay-run-not-found")
      refute has_element?(view, "#p0-replay-run-not-found[data-replay-section]")
      refute has_element?(view, "[data-replay-resize=section] + #p0-replay-run-not-found")
    end
  end

  describe "Send and Cancel" do
    test "Cancel takes Send's place while a send runs", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)

      send_button = "##{component(replay)}-send"
      cancel = "##{component(replay)}-cancel"

      assert has_element?(view, "#{send_button}.min-w-28:not(.hidden)")
      refute has_element?(view, cancel)

      update_component(view, replay, sending: true, tasks: %{send_replay: {make_ref(), self()}})

      # The hook keeps its element, disabled, so the shortcut does nothing.
      assert has_element?(view, "#{send_button}.hidden[disabled][phx-hook='ReplaySend']")
      assert has_element?(view, "#{cancel}[type=button][phx-click='cancel_replay'].min-w-28")
      assert has_element?(view, "#{cancel} .hero-stop")
      refute render(view) =~ "Sending…"
    end
  end

  describe "the shortcut" do
    test "Send carries the hook and its tooltip, in the tab", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)

      button = "##{component(replay)}-send[phx-hook='ReplaySend'][title='Send (Ctrl+↵)']"
      assert has_element?(view, button)
      assert has_element?(view, "[data-replay-request] #{button}")
    end

    test "a send while one is in flight is logged and starts nothing", %{conn: conn} = ctx do
      replay = key(ctx.exchange)
      view = mount_workbench(conn)
      open(view, replay)

      ref = make_ref()
      update_component(view, replay, sending: true, tasks: %{send_replay: {ref, self()}})

      log = capture_log(fn -> view |> form(form(replay)) |> render_submit() end)

      assert log =~ "Ignoring a send while one is in flight"
      render(view)
      assert %{send_replay: {^ref, _pid}} = tab(view, replay).state.session.tasks
    end
  end

  describe "the pages' ways in" do
    test "the Monitor's Replay", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=http")
      expected = key(ctx.exchange)

      view
      |> with_target("#http-tab")
      |> render_click("replay_exchange", %{"request_id" => ctx.exchange.id})

      assert_push_event(view, "workbench:open", %{item: ^expected})
      refute has_element?(view, "#monitor-replay-modal")
    end

    test "Search's Replay", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/search")
      expected = key(ctx.exchange)

      render_click(view, "replay_exchange", %{"request_id" => ctx.exchange.id})

      assert_push_event(view, "workbench:open", %{item: ^expected})
      refute has_element?(view, "#search-replay-modal")
    end

    test "the flow page's Send request", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant, %{host_pattern: "wbreplay-new.example.test"})
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions")
      expected = "replay:new?pipeline=#{pipeline.id}"

      # Nothing picked: the chooser, and its New request.
      view |> element("[id$='-send-request']") |> render_click()
      view |> element("[id$='-replay-picker-new']") |> render_click()

      assert_push_event(view, "workbench:open", %{item: ^expected})
    end

    test "the exchange tab's Replay", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, "exchange:#{ctx.exchange.id}")
      view |> element("#workbench-exchange-replay") |> render_click()
      render(view)

      assert tab_keys(view) == ["exchange:#{ctx.exchange.id}", key(ctx.exchange)]
    end

    test "the flow tab's Send request", %{conn: conn} = ctx do
      pipeline = pipeline(ctx.tenant, %{host_pattern: "wbreplay-new.example.test"})
      view = mount_workbench(conn)
      open(view, "pipeline-flow:#{pipeline.id}?pipeline_tab=executions")
      render(view)

      view |> element("[id$='-send-request']") |> render_click()
      view |> element("[id$='-replay-picker-new']") |> render_click()
      render(view)

      assert "replay:new?pipeline=#{pipeline.id}" in tab_keys(view)
    end
  end
end
