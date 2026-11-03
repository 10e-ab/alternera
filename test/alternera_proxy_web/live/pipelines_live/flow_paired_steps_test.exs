defmodule AlterneraProxyWeb.PipelinesLive.FlowPairedStepsTest do
  @moduledoc """
  A Throttle or Circuit breaker step that opens the rest of the exchange
  and its Close in After, on the flow's canvas: the step picker offers
  the openers in Before only and never Close, a pick brings the Close
  into the draft at its mirror place, a pair is removed as one, a Close
  does not move past another, and both halves carry the opener's id as a
  badge (`FlowGraph`'s `pair`, `ExchangePairs`).

  async: false — an editing session runs, registered by its pipeline's key.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph

  @loop %{
    "id" => "loop",
    "plugin" => "for_each",
    "settings" => %{
      "inline" => true,
      "each" => %{"in" => "request_body", "path" => "$.items"},
      "targets" => []
    },
    "steps" => [%{"id" => "a", "plugin" => "return", "settings" => %{"value" => "a"}}]
  }

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-pairs-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Flow pairs #{System.unique_integer([:positive])}",
          host_pattern: "flow-pairs-#{tenant.id}.example.com",
          priority: 50,
          before: [
            %{"id" => "erp-breaker", "plugin" => "circuit_breaker", "settings" => %{}},
            @loop,
            %{
              "id" => "erp-turn",
              "plugin" => "throttle",
              "settings" => %{"calls" => 10, "per_ms" => 5000}
            }
          ],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}],
          after: [
            %{"id" => "erp-turn-close", "plugin" => "close", "settings" => %{"of" => "erp-turn"}},
            %{"id" => "mark", "plugin" => "rewrite", "settings" => %{"rewrites" => []}},
            %{
              "id" => "erp-breaker-close",
              "plugin" => "close",
              "settings" => %{"of" => "erp-breaker"}
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline, key: key}
  end

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view
  end

  defp edit(view) do
    render_hook(view, "select_node", %{"path" => "pipeline"})
    view
  end

  defp draft(key, section),
    do:
      key
      |> Sessions.lookup()
      |> Session.snapshot()
      |> Map.fetch!(:document)
      |> Map.fetch!(section)

  # The flow draws a draft's changes a moment after they stop coming
  # (`FlowState.schedule_follow/1`): wait that moment out.
  defp settle(view) do
    _ = :sys.get_state(view.pid)
    Process.sleep(Application.get_env(:alternera_proxy, :flow_follow_draft_ms) + 30)
    _ = :sys.get_state(view.pid)
  end

  defp ids(key, section), do: key |> draft(section) |> Enum.map(& &1["id"])

  test "both halves of a pair carry the opener's id as a badge", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)

    assert has_element?(view, "[id='pipeline-flow-pair-before/2']", "erp-turn")
    assert has_element?(view, "[id='pipeline-flow-pair-after/0']", "erp-turn")
    assert has_element?(view, "[id='pipeline-flow-pair-before/0']", "erp-breaker")
    assert has_element?(view, "[id='pipeline-flow-pair-after/2']", "erp-breaker")
    refute has_element?(view, "[id='pipeline-flow-pair-after/1']")

    render_hook(view, "select_node", %{"path" => "after/0"})

    assert has_element?(
             view,
             "#pipeline-flow-details-pair",
             "Close erp-turn: gives the turn back"
           )

    render_hook(view, "select_node", %{"path" => "after/2"})
    assert has_element?(view, "#pipeline-flow-details-pair", "counts the response status")

    render_hook(view, "select_node", %{"path" => "before/2"})
    assert has_element?(view, "#pipeline-flow-details-pair", "Holds until its Close in After")
  end

  test "a bracket joins each opener to its Close, the outer pair a level further out",
       %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)

    assert has_element?(
             view,
             "#pipeline-flow-pair-line-erp-turn[data-from='before/2'][data-to='after/0'][data-level='0'][data-label='erp-turn']"
           )

    assert has_element?(
             view,
             "#pipeline-flow-pair-line-erp-breaker[data-from='before/0'][data-to='after/2'][data-level='1'][data-label='erp-breaker']"
           )

    assert has_element?(
             view,
             "#pipeline-flow-pair-lines-svg[phx-update='ignore'][data-flow-pair-svg]"
           )

    # The row leaves room for both levels.
    assert has_element?(view, ".alternera-flow-seq[style*='--flow-pair-levels: 2']")
  end

  test "a pair draws its bracket only with both halves; crossing pairs take different levels" do
    lines = fn pipeline -> pipeline |> FlowGraph.build() |> FlowGraph.pair_lines() end

    assert lines.(%{
             "before" => [%{"id" => "t", "plugin" => "throttle", "settings" => %{}}],
             "after" => [%{"id" => "x", "plugin" => "rewrite", "settings" => %{}}]
           }) == []

    # Closes out of mirror order (written by hand): the brackets cross, so
    # they stand on different levels rather than on one line.
    assert [%{key: "a", level: 0}, %{key: "b", level: 1}] =
             lines.(%{
               "before" => [
                 %{"id" => "a", "plugin" => "throttle", "settings" => %{}},
                 %{"id" => "b", "plugin" => "circuit_breaker", "settings" => %{}}
               ],
               "after" => [
                 %{"id" => "a-close", "plugin" => "close", "settings" => %{"of" => "a"}},
                 %{"id" => "b-close", "plugin" => "close", "settings" => %{"of" => "b"}}
               ]
             })

    # A wrapper's scope keeps its pairs apart from the pipeline's.
    assert [%{key: "w0:t", from: "w0:before/0", to: "w0:after/0", level: 0}] =
             %{
               "before" => [%{"id" => "t", "plugin" => "throttle", "settings" => %{}}],
               "after" => [
                 %{"id" => "t-close", "plugin" => "close", "settings" => %{"of" => "t"}}
               ]
             }
             |> FlowGraph.build(scope: "w0")
             |> FlowGraph.pair_lines()
  end

  test "the picker offers the openers in Before only, never Close; the guards are around steps there",
       %{conn: conn, pipeline: pipeline} do
    view = conn |> open(pipeline) |> edit()

    render_hook(view, "flow_add_at", %{"list" => "before", "index" => "0"})
    assert has_element?(view, "#pipeline-flow-add-throttle", "Throttle: the rest of the exchange")

    assert has_element?(
             view,
             "#pipeline-flow-add-circuit_breaker",
             "Circuit breaker: the rest of the exchange"
           )

    assert has_element?(view, "#pipeline-flow-add-container-throttle", "Throttle: around steps")
    refute has_element?(view, "#pipeline-flow-add-close")

    for list <- ~w(before/1/each after on_error) do
      render_hook(view, "flow_add_at", %{"list" => list, "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-plugins")
      refute has_element?(view, "#pipeline-flow-add-throttle"), "Throttle offered in #{list}"
      refute has_element?(view, "#pipeline-flow-add-close"), "Close offered in #{list}"
    end

    render_hook(view, "flow_add_at", %{"list" => "after", "index" => "0"})
    assert has_element?(view, "#pipeline-flow-add-container-throttle", "Throttle")
    refute has_element?(view, "#pipeline-flow-add-container-throttle", "around steps")
  end

  test "a pick brings its Close into After at the mirror place", %{
    conn: conn,
    pipeline: pipeline,
    key: key
  } do
    view = conn |> open(pipeline) |> edit()

    # Between the breaker and the throttle: its Close below the
    # throttle's, above the breaker's.
    render_hook(view, "flow_add_at", %{"list" => "before", "index" => "1"})
    view |> element("#pipeline-flow-add-throttle") |> render_click()

    assert ["erp-breaker", added, "loop", "erp-turn"] = ids(key, "before")

    assert ids(key, "after") == ["erp-turn-close", "#{added}-close", "mark", "erp-breaker-close"]

    assert %{"plugin" => "close", "settings" => %{"of" => ^added}} =
             Enum.at(draft(key, "after"), 1)
  end

  test "removing either half removes the pair", %{conn: conn, pipeline: pipeline, key: key} do
    view = conn |> open(pipeline) |> edit()

    render_hook(view, "flow_remove", %{"path" => "before/2"})
    assert ids(key, "before") == ["erp-breaker", "loop"]
    assert ids(key, "after") == ["mark", "erp-breaker-close"]

    render_hook(view, "flow_remove", %{"path" => "after/1"})
    assert ids(key, "before") == ["loop"]
    assert ids(key, "after") == ["mark"]
  end

  test "moving an opener reorders the Closes; a Close never passes another",
       %{conn: conn, pipeline: pipeline, key: key} do
    view = conn |> open(pipeline) |> edit()

    render_hook(view, "flow_move", %{"path" => "before/2", "list" => "before", "index" => "0"})
    assert ids(key, "before") == ["erp-turn", "erp-breaker", "loop"]
    assert ids(key, "after") == ["erp-breaker-close", "mark", "erp-turn-close"]

    # Past "mark" is fine; past the other Close is refused.
    render_hook(view, "flow_move", %{"path" => "after/0", "list" => "after", "index" => "2"})
    assert ids(key, "after") == ["mark", "erp-breaker-close", "erp-turn-close"]

    render_hook(view, "flow_move", %{"path" => "after/1", "list" => "after", "index" => "3"})
    assert ids(key, "after") == ["mark", "erp-breaker-close", "erp-turn-close"]
    assert render(view) =~ "does not move past another Close"

    # An opener into the For each, refused.
    render_hook(view, "flow_move", %{
      "path" => "before/0",
      "list" => "before/2/each",
      "index" => "0"
    })

    assert ids(key, "before") == ["erp-turn", "erp-breaker", "loop"]
  end

  test "On refusal: Skip to After goes into the draft, Fail takes it out; the Close says where refusals land",
       %{conn: conn, pipeline: pipeline, key: key} do
    view = conn |> open(pipeline) |> edit()
    render_hook(view, "select_node", %{"path" => "before/2"})

    turn = fn -> key |> draft("before") |> Enum.find(&(&1["id"] == "erp-turn")) end
    skip = "#pipeline-flow-step-editor [id$='-guard-on_refusal-skip_to_after']"
    fail = "#pipeline-flow-step-editor [id$='-guard-on_refusal-fail']"

    assert has_element?(view, "#{fail}[aria-checked='true']")

    # Both fail on a refusal: On error's list names their errors.
    assert has_element?(view, "#pipeline-flow-on_error-raises-type-throttled", "429")
    assert has_element?(view, "#pipeline-flow-on_error-raises-type-throttled-from-before-2")
    assert has_element?(view, "#pipeline-flow-on_error-raises-type-circuit_open", "503")
    assert has_element?(view, "#pipeline-flow-on_error-raises-type-circuit_open-from-before-0")

    view |> element(skip) |> render_click()
    assert %{"settings" => %{"on_refusal" => "skip_to_after"}} = turn.()

    settle(view)
    render_hook(view, "select_node", %{"path" => "after/0"})

    assert has_element?(
             view,
             "#pipeline-flow-details-pair",
             "Refused exchanges skip to here: the steps below it run on the 429."
           )

    assert has_element?(view, "#pipeline-flow-step-editor [id$='-close-lands']", "run on the 429")

    refute has_element?(view, "#pipeline-flow-on_error-raises-type-throttled")
    assert has_element?(view, "#pipeline-flow-on_error-raises-type-circuit_open-from-before-0")

    # The breaker's Close is not the throttle's.
    render_hook(view, "select_node", %{"path" => "after/2"})
    refute has_element?(view, "#pipeline-flow-details-pair", "Refused exchanges")

    render_hook(view, "select_node", %{"path" => "before/2"})
    view |> element(fail) |> render_click()
    assert turn.()["settings"] == %{"calls" => 10, "per_ms" => 5000}

    settle(view)
    render_hook(view, "select_node", %{"path" => "after/0"})
    assert has_element?(view, "#pipeline-flow-details-pair", "gives the turn back")
    refute has_element?(view, "#pipeline-flow-details-pair", "Refused exchanges")
    assert has_element?(view, "#pipeline-flow-on_error-raises-type-throttled-from-before-2")
  end

  test "an opener's Policy has no On failure select; other steps keep theirs",
       %{conn: conn, pipeline: pipeline} do
    view = conn |> open(pipeline) |> edit()

    render_hook(view, "select_node", %{"path" => "before/2"})
    refute has_element?(view, "#pipeline-flow-node-on-error")
    assert has_element?(view, "[id^='pipeline-flow-node-timeout-']")

    render_hook(view, "select_node", %{"path" => "after/1"})
    assert has_element?(view, "#pipeline-flow-node-on-error")
  end

  test "renaming an opener renames its Close", %{conn: conn, pipeline: pipeline, key: key} do
    view = conn |> open(pipeline) |> edit()
    render_hook(view, "select_node", %{"path" => "before/2"})

    render_hook(view, "flow_set_node", %{
      "_target" => ["step_id"],
      "path" => "before/2",
      "step_id" => "erp-slot"
    })

    assert ids(key, "before") == ["erp-breaker", "loop", "erp-slot"]

    assert [%{"id" => "erp-slot-close", "settings" => %{"of" => "erp-slot"}} | _] =
             draft(key, "after")
  end

  test "the Text layout writes a pair as plain steps and reads it back into the draft as typed",
       %{conn: conn, pipeline: pipeline, key: key} do
    view = open(conn, pipeline)
    view |> element("#pipeline-flow-layout-text") |> render_click()

    text =
      view
      |> element("#pipeline-text-source")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    assert text =~ "plugin: throttle"
    assert text =~ "plugin: close"
    assert text =~ "of: erp-turn"

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_change", %{
      "text" => String.replace(text, "calls: 10", "calls: 12")
    })

    assert_push_event(view, "pipeline_text:diagnostics", %{diagnostics: []})

    assert %{"settings" => %{"calls" => 12, "per_ms" => 5000}} =
             Enum.find(draft(key, "before"), &(&1["id"] == "erp-turn"))

    assert ids(key, "after") == ["erp-turn-close", "mark", "erp-breaker-close"]
    assert %{"settings" => %{"of" => "erp-turn"}} = hd(draft(key, "after"))
  end

  test "the graph marks an opener and its Close with the opener's id" do
    flow =
      FlowGraph.build(%{
        "before" => [
          %{"id" => "t", "plugin" => "throttle", "settings" => %{"max_concurrent" => 1}}
        ],
        "after" => [%{"id" => "t-close", "plugin" => "close", "settings" => %{"of" => "t"}}]
      })

    assert FlowGraph.find(flow, "before/0").pair == %{role: :opener, id: "t"}
    assert FlowGraph.find(flow, "after/0").pair == %{role: :close, id: "t"}
  end
end
