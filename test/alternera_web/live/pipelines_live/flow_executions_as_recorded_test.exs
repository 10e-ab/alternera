defmodule AlterneraWeb.PipelinesLive.FlowExecutionsAsRecordedTest do
  @moduledoc """
  The flow's Executions tab shows the execution picked As recorded
  (`FlowExecutionMode`): the revision it ran on, read only, with the
  recorded outcomes and nothing run again; the Preview toggle runs the
  exchange through a revision picked (the draft, the current one, an
  earlier one), kept in the address as `?execution_preview=` and held for
  every pick and across the tab. An open
  draft is never drawn nor changed by As recorded.

  The pipeline holds a response cache: its execution was recorded as a
  miss whose Close kept the response, which a preview (a dry run, that
  never stores) says it would not keep.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.ResponseCacheStores
  alias Alternera.Pipelines.Store
  alias Alternera.Proxy.HttpExchange
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTimings

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-as-recorded-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "As recorded #{System.unique_integer([:positive])}",
          host_pattern: "as-recorded-#{tenant.id}.example.test",
          priority: 50,
          enabled: true,
          before: [
            %{"id" => "rc", "plugin" => "response_cache", "settings" => %{"key" => "fixed"}}
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [%{"id" => "rc-close", "plugin" => "close", "settings" => %{"of" => "rc"}}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline, key: key}
  end

  defp exchange(tenant) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://as-recorded-#{tenant.id}.example.test/rates",
      status_code: 200,
      client_ip: "127.0.0.1",
      request_headers: %{},
      response_headers: %{"content-type" => "text/plain"},
      response_text_body: "fresh",
      response_body_size: 5,
      response_storage_type: :inline_text,
      response_content_type: "text/plain",
      response_time_us: 3322,
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # As traffic recorded it: the lookup missed, the Close kept the response.
  @kept_steps [
    %{
      "id" => "rc",
      "plugin" => "response_cache",
      "path" => "before/0",
      "outcome" => "applied",
      "time_us" => 41,
      "summary" => %{"cache" => %{"status" => "miss", "key" => "fixed"}}
    },
    %{
      "id" => "rc-close",
      "plugin" => "close",
      "path" => "after/0",
      "outcome" => "applied",
      "time_us" => 17,
      "summary" => %{"cache" => %{"status" => "miss", "kept" => true}}
    }
  ]

  defp record(tenant, pipeline, exchange, attrs \\ %{}) do
    PipelineExecution
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          pipeline_id: pipeline.id,
          pipeline_revision: pipeline.revision,
          exchange_id: exchange.id,
          method: "GET",
          original_url: exchange.url,
          transformed_url: exchange.url,
          conditions_matched: true,
          summary: %{"steps" => @kept_steps},
          execution_time_us: 900,
          step_time_us: 58,
          success: true
        },
        attrs
      )
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp executions(conn, pipeline, query \\ "") do
    {:ok, view, _html} =
      live(conn, ~p"/pipelines/#{pipeline}/flow" <> "?pipeline_tab=executions" <> query)

    render_async(view)
    view
  end

  defp flow(view), do: :sys.get_state(view.pid).socket.assigns.flow

  # The pills a node's box shows, as their text.
  defp pills(view, path) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s|[data-flow-node="#{path}"] .alternera-pill|)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp mode(view, mode) do
    view |> element("#pipeline-flow-execution-mode-#{mode}") |> render_click()
    render_async(view)
    view
  end

  defp preview_against(view, value) do
    view
    |> element("#pipeline-flow-execution-preview-form")
    |> render_change(%{"revision" => value})

    render_async(view)
    view
  end

  defp heading(view),
    do:
      view
      |> element("#pipeline-flow-execution-mode-heading")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

  defp query_of(view), do: view |> assert_patch() |> URI.parse() |> Map.get(:query) |> to_string()

  defp save_revision(tenant, pipeline, attrs) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, tenant: tenant.id, authorize?: false)
    |> Ash.update!(tenant: tenant.id, authorize?: false)
  end

  test "opening Executions shows the recorded revision and path, running nothing",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-execution-mode-recorded[aria-checked='true']")
    assert heading(view) =~ "As recorded · rev #{pipeline.revision} ·"

    # The Close kept the response, as recorded; a dry run never stores.
    assert "stored" in pills(view, "after/0")
    refute "not stored (preview)" in pills(view, "after/0")
    assert "miss" in pills(view, "before/0")

    # The current revision with no draft: the flow as opened, run again for nothing.
    state = flow(view)
    assert FlowState.recorded_view?(state)
    refute FlowState.view_only?(state)
    assert state.executions.home == nil
    assert state.preview.dry == nil

    # A row with no `match_ns` (recorded before it was kept) has no time.
    assert FlowState.dry_match(state) == %{
             matched?: true,
             us: nil,
             us_label:
               "Time to find this pipeline: matching it and the pipelines tried before it",
             recorded?: true,
             host?: nil,
             conditions: []
           }

    # What only a preview has.
    refute has_element?(view, "#pipeline-flow-inputs-button")
    refute has_element?(view, "#pipeline-flow-ignore-cache")
    refute has_element?(view, "#pipeline-flow-execution-preview-form")

    # The Response end says the exchange's recorded status.
    render_hook(view, "select_node", %{"path" => "match"})
    assert has_element?(view, "#pipeline-flow-match-recorded")
  end

  test "Preview runs the current revision, and As recorded comes back",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))
    view = executions(conn, pipeline)

    mode(view, "preview")

    assert has_element?(view, "#pipeline-flow-execution-mode-preview[aria-checked='true']")
    assert heading(view) =~ "Preview · rev #{pipeline.revision} · on the exchange of"
    assert "not stored (preview)" in pills(view, "after/0")
    assert has_element?(view, "#pipeline-flow-inputs-button")
    assert has_element?(view, "#pipeline-flow-ignore-cache")
    assert match?({:ok, _}, flow(view).preview.dry)
    refute FlowState.view_only?(flow(view))

    mode(view, "recorded")

    assert heading(view) =~ "As recorded · rev #{pipeline.revision}"
    assert "stored" in pills(view, "after/0")
    refute "not stored (preview)" in pills(view, "after/0")
  end

  test "an execution of an earlier revision draws that one, and previews any",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))
    saved = save_revision(tenant, pipeline, %{priority: 70})
    assert saved.revision == pipeline.revision + 1

    view = executions(conn, pipeline)

    assert flow(view).revision.number == pipeline.revision
    assert FlowState.historical?(flow(view))
    assert heading(view) =~ "As recorded · rev #{pipeline.revision}"
    assert "stored" in pills(view, "after/0")
    # Not the flow page's own revision callout: the bar says what is drawn.
    refute has_element?(view, "#pipeline-flow-revision")

    mode(view, "preview")
    assert heading(view) =~ "Preview · rev #{saved.revision}"
    assert flow(view).pipeline.revision == saved.revision
    assert query_of(view) =~ "execution_preview=current"

    assert has_element?(
             view,
             "#pipeline-flow-execution-preview-revision option[value='#{pipeline.revision}']",
             "(recorded)"
           )

    preview_against(view, to_string(pipeline.revision))

    assert heading(view) =~ "Preview · rev #{pipeline.revision}"
    assert flow(view).revision.number == pipeline.revision
    assert match?({:ok, _}, flow(view).preview.dry)
    assert "not stored (preview)" in pills(view, "after/0")
    assert query_of(view) =~ "execution_preview=#{pipeline.revision}"

    # Another tab draws the flow as it was opened again.
    view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
    assert flow(view).pipeline.revision == saved.revision
    refute FlowState.historical?(flow(view))
    refute FlowState.view_only?(flow(view))
  end

  test "an open draft is neither drawn nor changed, and can be previewed",
       %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
    record(tenant, pipeline, exchange(tenant))

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})

    view
    |> element("#pipeline-flow-pipeline-form")
    |> render_change(%{"_target" => ["pipeline", "name"], "pipeline" => %{"name" => "In draft"}})

    before = key |> Sessions.lookup() |> Session.snapshot()
    assert before.document["name"] == "In draft"

    view |> element("#pipeline-flow-mode-executions") |> render_click()
    render_async(view)

    # As recorded: the saved revision, no draft.
    assert flow(view).draft == nil
    assert flow(view).drawn_from.name == pipeline.name
    assert "stored" in pills(view, "after/0")

    # Send request still offers the unsaved changes.
    [%{exchange_id: sent}] = flow(view).executions.rows
    user = :sys.get_state(view.pid).socket.assigns.current_user
    assert %{replay_asked: %{draft?: true}} = FlowExecutions.replay(flow(view), sent, user)

    # Preview offers the draft first.
    mode(view, "preview")
    assert heading(view) =~ "Preview · your draft"
    assert flow(view).draft.dirty?
    assert has_element?(view, "#pipeline-flow-execution-preview-revision option[value='draft']")

    preview_against(view, "current")
    assert flow(view).draft == nil
    assert heading(view) =~ "Preview · rev #{pipeline.revision}"

    mode(view, "recorded")

    view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
    assert flow(view).draft.dirty?

    after_ = key |> Sessions.lookup() |> Session.snapshot()
    assert after_.document == before.document
    assert after_.changes == before.changes

    stored =
      Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)

    assert stored.name == pipeline.name
    assert stored.revision == pipeline.revision
  end

  test "the preview choice is in the address: a reload shows it; it holds for another pick and the tab",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    older = record(tenant, pipeline, exchange(tenant))
    record(tenant, pipeline, exchange(tenant))

    view = executions(conn, pipeline)
    mode(view, "preview")
    assert query_of(view) =~ "execution_preview=current"

    reloaded = executions(conn, pipeline, "&execution_preview=current")
    assert has_element?(reloaded, "#pipeline-flow-execution-mode-preview[aria-checked='true']")
    assert heading(reloaded) =~ "Preview · rev #{pipeline.revision}"

    reloaded |> element("#pipeline-flow-execution-pick-#{older.id}") |> render_click()
    render_async(reloaded)

    # Another execution is shown the same way (the address is unchanged).
    assert has_element?(reloaded, "#pipeline-flow-execution-mode-preview[aria-checked='true']")

    # So is the tab left and shown again.
    render_click(reloaded, "details_tab", %{"tab" => "configuration"})
    assert query_of(reloaded) =~ "execution_preview=current"
    render_click(reloaded, "details_tab", %{"tab" => "executions"})
    render_async(reloaded)
    assert query_of(reloaded) =~ "execution_preview=current"
    assert has_element?(reloaded, "#pipeline-flow-execution-mode-preview[aria-checked='true']")

    # As recorded is dropped from the address and holds the same way.
    mode(reloaded, "recorded")
    refute query_of(reloaded) =~ "execution_preview"
    reloaded |> element("#pipeline-flow-execution-pick-#{older.id}") |> render_click()
    assert has_element?(reloaded, "#pipeline-flow-execution-mode-recorded[aria-checked='true']")
  end

  test "a cache hit shows the Upstream skipped and no upstream time, though recorded applied",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    # As the runner recorded a hit before it skipped the pivot: the
    # Upstream applied, its outputs the cache's answer.
    hit = [
      %{
        "id" => "rc",
        "plugin" => "response_cache",
        "path" => "before/0",
        "outcome" => "responded",
        "time_us" => 41,
        "summary" => %{
          "cache" => %{"status" => "hit", "key" => "fixed"},
          "status" => 200,
          "skipped_to" => "after/0"
        }
      },
      %{
        "id" => "upstream",
        "plugin" => "upstream",
        "path" => "implementation/0",
        "outcome" => "applied",
        "summary" => %{"status" => 200},
        "outputs" => %{"status" => 200, "headers" => %{}}
      }
    ]

    record(tenant, pipeline, exchange(tenant), %{summary: %{"steps" => hit}})
    view = executions(conn, pipeline)

    refute "applied" in pills(view, "implementation/0")
    assert "skipped" in pills(view, "implementation/0")
    assert FlowTimings.build(flow(view)).upstream_us == nil

    # Its details: the outputs are the cache's answer; no times of its own and
    # no preview controls, as nothing runs.
    render_hook(view, "select_node", %{"path" => "implementation/0"})
    assert has_element?(view, "[id$='-outputs']", "the answer the cache gave")
    refute has_element?(view, "[id$='-timing']")
    refute has_element?(view, "[id$='-upstream-call']")
    refute has_element?(view, "[id$='-own-response']")

    # The cache's hit shows the answer it gave: the exchange's own response.
    render_hook(view, "select_node", %{"path" => "before/0"})
    assert has_element?(view, "[id$='-own-response']", "The answer it gave")
    assert has_element?(view, "[id$='-own-response']", "fresh")
    assert has_element?(view, "[id$='-own-response'] dl", "content-type")
    # The headers folded, the body open, each behind its own toggle.
    assert has_element?(view, "[id$='-own-exchange-headers-fold'].hidden")
    assert has_element?(view, "[id$='-own-exchange-headers-fold-toggle'][aria-expanded='false']")
    assert has_element?(view, "[id$='-own-exchange-body-fold']:not(.hidden)")
  end

  test "an Upstream that ran shows the body it sent",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    upstream = %{
      "id" => "upstream",
      "plugin" => "upstream",
      "path" => "implementation/0",
      "outcome" => "applied",
      "summary" => %{"status" => 200},
      "outputs" => %{"status" => 200, "headers" => %{}}
    }

    record(tenant, pipeline, exchange(tenant), %{summary: %{"steps" => @kept_steps ++ [upstream]}})

    view = executions(conn, pipeline)
    render_hook(view, "select_node", %{"path" => "implementation/0"})

    assert has_element?(view, "[id$='-own-response']", "fresh")
    # Its status once, as an output, not again in its summary.
    assert has_element?(view, "[data-output='status']")
    refute has_element?(view, "[data-summary='status']")
  end

  test "a Response cache step shows what its store holds now under the key the run looked up",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    hit = %{
      "id" => "rc",
      "plugin" => "response_cache",
      "path" => "before/0",
      "outcome" => "responded",
      "summary" => %{"cache" => %{"status" => "hit", "key" => "fixed"}, "skipped_to" => "after/0"}
    }

    record(tenant, pipeline, exchange(tenant), %{summary: %{"steps" => [hit]}})

    [%{ref: ref}] =
      ResponseCacheStores.caches(tenant.id, to_string(pipeline.id), Flow.sections(pipeline))

    :ok =
      Store.put(
        tenant.id,
        ref,
        "fixed",
        %{
          "status" => 200,
          "headers" => [["content-type", "application/json"]],
          "body" => ~s({"rate":1}),
          "trailers" => []
        },
        kind: :response
      )

    before = Store.stats(tenant.id, ref)
    view = executions(conn, pipeline)
    render_hook(view, "select_node", %{"path" => "before/0"})

    assert view |> element("[id$='-cache-entry-body-code']") |> render() =~ "&quot;rate&quot;: 1"
    # Looking counts no hit: the store's counters are the traffic's.
    assert Store.stats(tenant.id, ref).hits == before.hits

    {:ok, true} = Store.delete(tenant.id, ref, "fixed")
    view |> element("[id$='-cache-entry-refresh']") |> render_click()

    assert has_element?(
             view,
             "[id$='-cache-entry-none']",
             "Nothing is cached under this key now."
           )
  end

  test "a recording of a hit of the cache around Upstream shows the Upstream skipped" do
    steps = [
      %{
        "id" => "rc",
        "type" => "cache",
        "path" => "implementation/0",
        "outcome" => "responded",
        "cache" => %{"status" => "hit", "key" => "fixed"}
      },
      %{
        "id" => "up",
        "plugin" => "upstream",
        "path" => "implementation/0/0",
        "outcome" => "applied",
        "summary" => %{"status" => 200}
      }
    ]

    assert FlowState.answered_on_request(steps) == "the cache answered"

    assert [_cache, %{"outcome" => "skipped", "summary" => %{"reason" => "the cache answered"}}] =
             FlowState.pivot_skipped(steps)

    # A cache container elsewhere wraps other steps: its hit answers nothing.
    elsewhere = [%{hd(steps) | "path" => "before/0"} | tl(steps)]
    assert FlowState.answered_on_request(elsewhere) == nil
    assert FlowState.pivot_skipped(elsewhere) == elsewhere
  end

  test "a recording of a Before step that skipped to After names the cache only for a hit" do
    upstream = %{
      "id" => "up",
      "plugin" => "upstream",
      "path" => "implementation/0",
      "outcome" => "applied",
      "summary" => %{"status" => 200}
    }

    hit = %{
      "id" => "rc",
      "plugin" => "response_cache",
      "path" => "before/0",
      "outcome" => "responded",
      "summary" => %{"skipped_to" => "after/0", "cache" => %{"status" => "hit"}}
    }

    refused = %{
      "id" => "turn",
      "plugin" => "throttle",
      "path" => "before/0",
      "outcome" => "responded",
      "summary" => %{"skipped_to" => "after/0", "refused" => "throttled"}
    }

    assert FlowState.answered_on_request([hit, upstream]) == "the cache answered"
    assert FlowState.answered_on_request([refused, upstream]) == "Before answered"

    assert [_hit, %{"outcome" => "skipped", "summary" => %{"reason" => "the cache answered"}}] =
             FlowState.pivot_skipped([hit, upstream])
  end

  test "a Response cache step on a named store reads the entry under the cache's own key",
       %{conn: conn, tenant: tenant} do
    named =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Named cache #{System.unique_integer([:positive])}",
          host_pattern: "as-recorded-#{tenant.id}.example.test",
          priority: 60,
          enabled: true,
          before: [
            %{
              "id" => "rc",
              "plugin" => "response_cache",
              "settings" => %{"key" => "fixed", "store" => "rates"}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [%{"id" => "rc-close", "plugin" => "close", "settings" => %{"of" => "rc"}}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    hit = %{
      "id" => "rc",
      "plugin" => "response_cache",
      "path" => "before/0",
      "outcome" => "responded",
      "summary" => %{"cache" => %{"status" => "hit", "key" => "fixed"}, "skipped_to" => "after/0"}
    }

    record(tenant, named, exchange(tenant), %{summary: %{"steps" => [hit]}})
    ref = {:named, "rates"}

    :ok =
      Store.put(
        tenant.id,
        ref,
        Store.CacheKey.entry_key(ref, "rc", "fixed"),
        %{"status" => 200, "headers" => [], "body" => "named body", "trailers" => []},
        kind: :response
      )

    view = executions(conn, named)
    render_hook(view, "select_node", %{"path" => "before/0"})
    assert view |> element("[id$='-cache-entry-body-code']") |> render() =~ "named body"
  end

  test "a step that failed in a body phase says why in its box",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    failed_close = %{
      "id" => "rc-close",
      "plugin" => "close",
      "path" => "after/0",
      "outcome" => "skipped",
      "response_body" => %{"outcome" => "failed", "error" => "json.decode: unexpected byte"}
    }

    record(tenant, pipeline, exchange(tenant), %{
      success: false,
      summary: %{"steps" => [hd(@kept_steps), failed_close]}
    })

    view = executions(conn, pipeline)
    render_hook(view, "select_node", %{"path" => "after/0"})

    assert %{"after/0" => [%{label: "Failed", lines: [{:del, "json.decode: unexpected byte"}]}]} =
             FlowState.canvas_changes(flow(view))
  end

  test "a step's box times every phase it ran in, a body phase's included",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    # As a Script on a request with a body records it: the head entry
    # skipped with no time of its own, the work and its time in the body's.
    body_cache = %{
      "id" => "rc",
      "plugin" => "response_cache",
      "path" => "before/0",
      "outcome" => "skipped",
      "summary" => %{},
      "request_body" => %{"outcome" => "applied", "time_us" => 219}
    }

    two_phase_close = %{
      "id" => "rc-close",
      "plugin" => "close",
      "path" => "after/0",
      "outcome" => "applied",
      "time_us" => 17,
      "response_body" => %{"outcome" => "applied", "time_us" => 5}
    }

    record(tenant, pipeline, exchange(tenant), %{
      summary: %{"steps" => [body_cache, two_phase_close]}
    })

    {outcomes, _scopes} = FlowState.outcomes(flow(executions(conn, pipeline)))

    assert %{time_us: 219} = outcomes["before/0"]
    assert %{time_us: 22} = outcomes["after/0"]
  end

  test "the Match box shows how long the cascade took to find the pipeline",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant), %{
      summary: %{"steps" => @kept_steps, "match_ns" => 12_000}
    })

    view = executions(conn, pipeline)

    assert view |> element("[data-flow-node='match']") |> render() =~ "12 µs"

    render_hook(view, "select_node", %{"path" => "match"})
    assert view |> element("[id$='-match-time']") |> render() =~ "Time to find this pipeline"
  end

  test "entering the tab again keeps the drawing of the same revision",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))
    save_revision(tenant, pipeline, %{priority: 70})

    view = executions(conn, pipeline)
    drawn = flow(view)
    assert drawn.revision.number == pipeline.revision

    render_click(view, "details_tab", %{"tab" => "executions"})

    again = flow(view)
    assert again.revision.number == pipeline.revision
    assert again.executions.home == drawn.executions.home
    assert again.drawn_from == drawn.drawn_from
    assert "stored" in pills(view, "after/0")
  end

  test "a draft's run says so, in the list and over the flow",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant), %{
      pipeline_revision: nil,
      summary: %{"steps" => @kept_steps, "draft_run" => true}
    })

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-recorded-gap", "A draft of the pipeline ran")
    refute has_element?(view, "#pipeline-flow-recorded-gap", "before revisions")
    assert [%{draft_run?: true, revision: nil}] = flow(view).executions.rows
  end

  test "an execution with no revision lays its outcomes over the pipeline as it is",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    steps =
      @kept_steps ++
        [%{"id" => "gone", "plugin" => "rewrite", "path" => "before/4", "outcome" => "applied"}]

    record(tenant, pipeline, exchange(tenant), %{
      pipeline_revision: nil,
      summary: %{"steps" => steps}
    })

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-recorded-gap", "recorded before revisions")
    assert has_element?(view, "#pipeline-flow-recorded-gap-unplaced", "gone")
    assert "stored" in pills(view, "after/0")
    assert FlowState.view_only?(flow(view))
  end
end
