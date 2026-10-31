defmodule AlterneraProxyWeb.WorkbenchSameKindTest do
  @moduledoc """
  Two items of one kind drawn at once in the Workbench's panes
  (`docs/WORKBENCH_DESIGN.md`, `Workbench.dom_prefix/1`): two pipeline
  editors, two test editors, two traces, two exchanges, two test
  executions and two exchanges' pipeline executions, each pair side by
  side, and two pipeline editors with two test editors in four panes.

  The first pane's item keeps its page's DOM ids; another pane's puts
  `p<n>-` before every id it draws. LiveViewTest raises on a duplicate id
  when it renders, and `assert_unique_ids/1` checks the whole page again
  and names any id drawn twice.

  Then two pipeline editors at work: an edit dirties only its own draft
  and tab, a save retitles only its tab, the preview's choice and the
  section fold menu act in one editor only, and Close and Escape act on the
  focused pane's tab.

  As in `workbench_live_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution
  alias AlterneraProxyWeb.WorkbenchLive

  # The same steps in both pipelines, so every id a step draws would clash
  # without the pane's prefix.
  @steps [
    %{
      "id" => "tag",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
    },
    %{
      "id" => "pick",
      "type" => "choice",
      "branches" => [
        %{
          "id" => "gets",
          "when" => [%{"type" => "method", "value" => "GET"}],
          "steps" => [
            %{
              "id" => "get",
              "plugin" => "rewrite",
              "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-get" => "1"}}]}
            }
          ]
        }
      ]
    },
    %{
      "id" => "script-1",
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => "return res.body"}
    },
    %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
  ]

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant(%{name: "WB same kind #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    on_exit(fn -> stop_sessions(tenant) end)

    opened =
      create_http_exchange(tenant, %{
        url: "https://same.example.test/opened?item=1",
        request_text_body: ~s({"b":2}),
        request_body_size: 7,
        response_text_body: ~s({"a":1}),
        response_body_size: 7
      })

    source = create_http_exchange(tenant, %{url: "https://same.example.test/source"})

    {:ok,
     conn: log_in_user(conn, ada),
     tenant: tenant,
     opened: opened,
     source: source,
     pipeline_one: create_pipeline(tenant, "One", source),
     pipeline_two: create_pipeline(tenant, "Two", source)}
  end

  defp create_pipeline(tenant, name, source) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "#{name} #{System.unique_integer([:positive])}",
        host_pattern: "same.example.test",
        priority: 50,
        conditions: [%{"type" => "method", "operator" => "equals", "value" => "GET"}],
        source_exchange_id: source.id,
        before: @steps
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp create_test(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Same #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          host_pattern: "same.example.com",
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"ok":true}),
          conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp stop_sessions(tenant) do
    for {{tenant_id, _kind, _id}, pid} <-
          Registry.select(AlterneraProxy.Editing.SessionRegistry, [
            {{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}
          ]),
        tenant_id == tenant.id,
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  # Opens `keys` in order and splits the last one into a pane on the right.
  defp split_with(conn, keys) do
    view = mount_workbench(conn)
    for key <- keys, do: open(view, key)
    view |> element("#workbench-split-right") |> render_click()
    view
  end

  defp item_id(key), do: AlterneraProxyWeb.Workbench.item_dom_id(key)

  # Every id on the page once.
  defp assert_unique_ids(view) do
    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[id]")
      |> LazyHTML.attribute("id")

    twice = for {id, count} <- Enum.frequencies(ids), count > 1, do: id
    assert twice == [], "ids drawn more than once: #{inspect(twice)}"
    ids
  end

  defp session_key(tenant, "pipeline:" <> id), do: Sessions.key(tenant.id, :pipeline, id)
  defp session_key(tenant, "test:" <> id), do: Sessions.key(tenant.id, :test, id)

  defp clients(tenant, key) do
    case Sessions.lookup(session_key(tenant, key)) do
      nil -> []
      pid -> Session.snapshot(pid).clients
    end
  end

  defp draft(tenant, key) do
    {:ok, draft} = Sessions.draft(session_key(tenant, key))
    draft
  end

  defp settle(view, tenant, keys) do
    for key <- List.wrap(keys),
        pid = Sessions.lookup(session_key(tenant, key)),
        do: :sys.get_state(pid)

    _ = render(view)
    :ok
  end

  defp pane_keys(view) do
    document = view |> render() |> LazyHTML.from_fragment()

    for strip <- [
          "#workbench-tabs",
          "#workbench-tabs-1",
          "#workbench-tabs-2",
          "#workbench-tabs-3"
        ],
        keys =
          document
          |> LazyHTML.query("#{strip} [data-workbench-tab]")
          |> LazyHTML.attribute("data-workbench-tab"),
        keys != [],
        do: keys
  end

  defp stored_name(ctx, pipeline),
    do: Ash.get!(Pipeline, pipeline.id, tenant: ctx.tenant.id, authorize?: false).name

  # Drops the reload copies pushed so far, so the next one asserted is new.
  defp flush_persisted(%{proxy: {ref, _topic, _}} = view) do
    receive do
      {^ref, {:push_event, "workbench:persist", _payload}} -> flush_persisted(view)
    after
      0 -> :ok
    end
  end

  describe "no id is drawn twice" do
    test "two pipeline editors previewing one exchange", %{conn: conn} = ctx do
      keys =
        for pipeline <- [ctx.pipeline_one, ctx.pipeline_two],
            do: "pipeline:#{pipeline.id}?exchange=#{ctx.opened.id}"

      view = split_with(conn, keys)

      ids = assert_unique_ids(view)
      assert "p0-pipeline-editor-form" in ids
      assert "p1-pipeline-editor-form" in ids
      assert "p1-pipeline-step-before-2-source" in ids
      assert has_element?(view, "#workbench-pane-1 #p1-pipeline-preview")
    end

    test "two new pipelines", %{conn: conn} = ctx do
      view = split_with(conn, ["pipeline:new", "pipeline:new?from_exchange=#{ctx.opened.id}"])

      assert_unique_ids(view)
      assert has_element?(view, "#workbench-pane-1 #p1-pipeline-editor-form")
    end

    test "two mock test editors", %{conn: conn} = ctx do
      mocks =
        for _n <- 1..2 do
          create_test(ctx.tenant, %{
            created_from_request_id: ctx.opened.id,
            response_headers: %{"content-type" => "application/json", "x-a" => "1"}
          })
        end

      view = split_with(conn, Enum.map(mocks, &("test:" <> &1.id)))

      assert_unique_ids(view)
      assert has_element?(view, "#workbench-pane-1 #p1-test-editor-form")
    end

    test "two probe test editors", %{conn: conn} = ctx do
      set_feature_flag(:probes_enabled, true)

      probes =
        for _n <- 1..2 do
          create_test(ctx.tenant, %{
            type: :probe,
            target_url: "https://api.example.com/api/orders",
            timeout_ms: 1_000,
            conditions: %{},
            request_headers: %{"x-old" => "1"},
            query_params: %{"q" => "1"}
          })
        end

      view = split_with(conn, Enum.map(probes, &("test:" <> &1.id)))

      assert_unique_ids(view)
      assert has_element?(view, "#workbench-pane-1 #p1-test-editor-form")
    end

    test "two traces with a member open in each", %{conn: conn} = ctx do
      traces =
        for name <- ["one", "two"] do
          root = create_http_exchange(ctx.tenant, %{url: "https://same.example.test/#{name}"})

          child =
            create_http_exchange(ctx.tenant, %{
              url: "https://same.example.test/#{name}/child",
              parent_exchange_id: root.id,
              trace_id: root.id
            })

          {root, child}
        end

      view = split_with(conn, Enum.map(traces, fn {root, _child} -> "trace:" <> root.id end))

      [{_root_one, child_one}, {_root_two, child_two}] = traces
      view |> element("#p0-trace-modal-toggle-#{child_one.id}") |> render_click()
      view |> element("#p1-trace-modal-toggle-#{child_two.id}") |> render_click()

      assert_unique_ids(view)
      assert has_element?(view, "#p0-trace-modal-detail-#{child_one.id}")
      assert has_element?(view, "#p1-trace-modal-detail-#{child_two.id}")
    end

    test "two exchanges", %{conn: conn} = ctx do
      view = split_with(conn, ["exchange:" <> ctx.opened.id, "exchange:" <> ctx.source.id])
      assert_unique_ids(view)
    end

    test "two exchanges' pipeline executions", %{conn: conn} = ctx do
      keys =
        for name <- ["one", "two"] do
          exchange =
            create_http_exchange(ctx.tenant, %{
              url: "https://same.example.test/pe/#{name}",
              applied_pipeline_ids: [ctx.pipeline_one.id]
            })

          PipelineExecution
          |> Ash.Changeset.for_create(:create, %{
            tenant_id: ctx.tenant.id,
            pipeline_id: ctx.pipeline_one.id,
            exchange_id: exchange.id,
            method: "GET",
            original_url: exchange.url,
            transformed_url: exchange.url,
            conditions_matched: true,
            summary: %{"steps" => []},
            execution_time_us: 900,
            success: true
          })
          |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

          "pipeline-executions:" <> exchange.id
        end

      view = split_with(conn, keys)

      assert_unique_ids(view)
      assert has_element?(view, "#workbench-pane-1 #p1-wb-pipeline-executions-header")
    end

    test "two executions of one test", %{conn: conn} = ctx do
      mock = create_test(ctx.tenant, %{})

      keys =
        for _n <- 1..2 do
          execution =
            TestExecution
            |> Ash.Changeset.for_create(
              :create,
              %{
                tenant_id: ctx.tenant.id,
                test_id: mock.id,
                execution_type: :mock,
                execution_result: :success,
                match_type: :conditions
              },
              authorize?: false
            )
            |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

          "test-execution:" <> execution.id
        end

      view = split_with(conn, keys)
      assert_unique_ids(view)
    end

    test "two pipeline editors and two test editors in four panes", %{conn: conn} = ctx do
      [a, b] = for p <- [ctx.pipeline_one, ctx.pipeline_two], do: "pipeline:" <> p.id
      [c, d] = for _n <- 1..2, do: "test:" <> create_test(ctx.tenant, %{}).id

      view = mount_workbench(conn)
      for key <- [a, b, c, d], do: open(view, key)

      # d goes right; c joins it and goes down; b goes down on the left.
      view |> element("#workbench-split-right") |> render_click()
      render_hook(view, "move_tab", %{"key" => c, "pane" => 1, "index" => 1})
      render_hook(view, "focus_pane", %{"pane" => 1})
      view |> element("#workbench-tab-#{3}-select") |> render_click()
      view |> element("#workbench-split-down") |> render_click()
      render_hook(view, "focus_pane", %{"pane" => 0})
      view |> element("#workbench-split-down") |> render_click()
      settle(view, ctx.tenant, [a, b, c, d])

      assert length(pane_keys(view)) == 4
      ids = assert_unique_ids(view)

      for prefix <- ["p0-", "p1-", "p2-", "p3-"] do
        assert Enum.any?(
                 ids,
                 &(&1 in [prefix <> "pipeline-editor-form", prefix <> "test-editor-form"])
               )
      end

      for key <- [a, b, c, d], do: assert([_] = clients(ctx.tenant, key))
    end
  end

  describe "two pipeline editors at work" do
    # One in the first pane, Two in the second (focused), both previewing
    # the opened exchange.
    setup %{conn: conn} = ctx do
      one = "pipeline:" <> ctx.pipeline_one.id
      two = "pipeline:" <> ctx.pipeline_two.id

      view =
        split_with(conn, [
          "#{one}?exchange=#{ctx.opened.id}",
          "#{two}?exchange=#{ctx.opened.id}"
        ])

      settle(view, ctx.tenant, [one, two])
      %{view: view, one: one, two: two}
    end

    test "each is in its own session, with its own form and footer", %{view: view} = ctx do
      assert has_element?(view, "#workbench-pane-0 ##{item_id(ctx.one)} #p0-pipeline-editor-form")
      assert has_element?(view, "#workbench-pane-1 ##{item_id(ctx.two)} #p1-pipeline-editor-form")

      assert has_element?(
               view,
               "#workbench-pane-0-actions #wb-pipeline-editor-save[form='p0-pipeline-editor-form']"
             )

      assert has_element?(
               view,
               "#workbench-pane-1-actions #wb-pipeline-editor-pane-1-save[form='p1-pipeline-editor-form']"
             )

      assert has_element?(
               view,
               "#p1-pipeline-editor-form[data-presence-id='p1-editing-presence']"
             )

      assert [_] = clients(ctx.tenant, ctx.one)
      assert [_] = clients(ctx.tenant, ctx.two)
    end

    test "an edit dirties its own draft and tab only", %{view: view} = ctx do
      view
      |> form("#p1-pipeline-editor-form", %{"pipeline" => %{"name" => "Two, unsaved"}})
      |> render_change(%{"_target" => ["pipeline", "name"]})

      settle(view, ctx.tenant, [ctx.one, ctx.two])
      assert draft(ctx.tenant, ctx.two).dirty
      assert draft(ctx.tenant, ctx.two).document["name"] == "Two, unsaved"
      refute draft(ctx.tenant, ctx.one).dirty

      # One is clean: its Close closes it at once, and Two, alone again,
      # takes the first pane's ids with its draft.
      view |> element("#workbench-pane-0-close") |> render_click()
      assert pane_keys(view) == [[ctx.two]]

      assert has_element?(
               view,
               "#p0-pipeline-editor-form #p0-pipeline_name[value='Two, unsaved']"
             )

      view |> element("#workbench-close") |> render_click()
      assert has_element?(view, "#wb-pipeline-editor-close-warning")
    end

    test "a save retitles its own tab only", %{view: view} = ctx do
      view
      |> form("#p1-pipeline-editor-form", %{"pipeline" => %{"name" => "Two renamed"}})
      |> render_change(%{"_target" => ["pipeline", "name"]})

      settle(view, ctx.tenant, ctx.two)
      view |> form("#p1-pipeline-editor-form") |> render_submit()
      settle(view, ctx.tenant, [ctx.one, ctx.two])

      assert has_element?(
               view,
               "#workbench-tabs-1 [data-workbench-tab='#{ctx.two}']",
               "Two renamed"
             )

      refute has_element?(
               view,
               "#workbench-tabs [data-workbench-tab='#{ctx.one}']",
               "Two renamed"
             )

      assert stored_name(ctx, ctx.pipeline_two) == "Two renamed"
      assert stored_name(ctx, ctx.pipeline_one) == ctx.pipeline_one.name
    end

    test "the preview's choice changes in one editor only", %{view: view} do
      assert has_element?(view, "#p0-pipeline-preview-option-opened[aria-pressed='true']")
      assert has_element?(view, "#p1-pipeline-preview-option-opened[aria-pressed='true']")

      flush_persisted(view)
      view |> element("#p1-pipeline-preview-option-source") |> render_click()

      assert has_element?(view, "#p1-pipeline-preview-option-source[aria-pressed='true']")
      assert has_element?(view, "#p0-pipeline-preview-option-opened[aria-pressed='true']")
      refute has_element?(view, "#p0-pipeline-preview-option-source[aria-pressed='true']")

      assert_push_event(view, "workbench:persist", %{items: items})
      [stored_one, stored_two] = Enum.map(items, & &1.key)
      assert stored_two =~ "preview=source"
      refute stored_one =~ "preview=source"
    end

    test "a section's fold menu folds that editor's cards only", %{view: view} do
      assert has_element?(view, "#p0-pipeline-step-before-0-card-body:not(.hidden)")
      assert has_element?(view, "#p1-pipeline-step-before-0-card-body:not(.hidden)")

      view |> element("#p1-pipeline-section-before-fold-steps-collapse") |> render_click()

      assert has_element?(view, "#p1-pipeline-step-before-0-card-body.hidden")
      assert has_element?(view, "#p0-pipeline-step-before-0-card-body:not(.hidden)")
    end

    test "Escape asks in the focused pane, then closes the other's tab there",
         %{view: view} = ctx do
      view
      |> form("#p1-pipeline-editor-form", %{"pipeline" => %{"name" => "Two, unsaved"}})
      |> render_change(%{"_target" => ["pipeline", "name"]})

      settle(view, ctx.tenant, ctx.two)

      # The second pane has the focus: its dirty editor asks.
      render_hook(view, "close_selected", %{})
      assert has_element?(view, "#wb-pipeline-editor-pane-1-close-warning")
      refute has_element?(view, "#wb-pipeline-editor-close-warning")
      assert pane_keys(view) == [[ctx.one], [ctx.two]]

      # The first pane's clean editor closes at once.
      render_hook(view, "focus_pane", %{"pane" => 0})
      render_hook(view, "close_selected", %{})
      assert pane_keys(view) == [[ctx.two]]
    end

    test "Discard and close in the second pane drops that draft only", %{view: view} = ctx do
      view
      |> form("#p1-pipeline-editor-form", %{"pipeline" => %{"name" => "Two, unsaved"}})
      |> render_change(%{"_target" => ["pipeline", "name"]})

      settle(view, ctx.tenant, ctx.two)
      view |> element("#workbench-pane-1-close") |> render_click()
      view |> element("#wb-pipeline-editor-pane-1-close-discard") |> render_click()
      settle(view, ctx.tenant, [ctx.one, ctx.two])

      assert_push_event(view, "notification", %{message: "Unsaved changes discarded"})
      assert pane_keys(view) == [[ctx.one]]
      refute draft(ctx.tenant, ctx.two).dirty
      assert stored_name(ctx, ctx.pipeline_two) == ctx.pipeline_two.name
    end
  end

  describe "two test editors at work" do
    test "the second pane's Discard and close drops its new test only", %{conn: conn} = ctx do
      saved = "test:" <> create_test(ctx.tenant, %{}).id
      view = mount_workbench(conn)
      open(view, saved)
      open(view, "test:new?type=mock")
      view |> element("#workbench-split-right") |> render_click()
      [[^saved], [new_key]] = pane_keys(view)

      view
      |> form("#p1-test-editor-form", %{"test" => %{"name" => "Scratch"}})
      |> render_change()

      view |> element("#workbench-pane-1-close") |> render_click()
      assert has_element?(view, "#wb-test-editor-pane-1-close-warning")

      view |> element("#wb-test-editor-pane-1-close-discard") |> render_click()
      settle(view, ctx.tenant, saved)

      assert pane_keys(view) == [[saved]]
      refute new_key == saved
      assert has_element?(view, "#p0-test-editor-form")
    end
  end
end
