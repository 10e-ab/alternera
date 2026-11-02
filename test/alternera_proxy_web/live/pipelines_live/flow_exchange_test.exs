defmodule AlterneraProxyWeb.PipelinesLive.FlowExchangeTest do
  @moduledoc """
  The flow view keeps the exchange it previews, everywhere: every way out
  of a flow (a Call step's callee, a wrapper's name, Open in editor, Edit
  on the page and in the Workbench tab) carries it, and a pipeline another
  calls, opened from its caller, is dry-run as that call runs it, with the
  inputs the recorded Call step passed, as the editor previews it.

  Each of these was found broken once in use; this file is their
  regression net.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxyWeb.PipelinesLive.FlowInputs
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.WorkbenchLive

  @item "100000001"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-exchange-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    # The called pipeline: it declares item_number and branches on it, as
    # `erp · get item` does; without the caller's value it fails.
    callee =
      create_pipeline(tenant, %{
        name: "Part #{System.unique_integer([:positive])}",
        parameters: [%{"name" => "item_number", "required" => true, "type" => "text"}],
        implementation: [
          %{
            "type" => "choice",
            "id" => "found",
            "branches" => [
              %{
                "when" => [
                  %{
                    "type" => "input",
                    "name" => "item_number",
                    "operator" => "equals",
                    "value" => @item
                  }
                ],
                "steps" => [
                  %{
                    "id" => "canonical",
                    "plugin" => "respond",
                    "settings" => %{"status" => 200, "body" => "found"}
                  }
                ]
              }
            ],
            "otherwise" => [%{"id" => "no-items-found", "plugin" => "fail", "settings" => %{}}]
          }
        ]
      })

    call = %{
      "id" => "get-part",
      "plugin" => "call",
      "settings" => %{
        "pipeline_id" => callee.id,
        "inputs" => [%{"name" => "item_number", "value" => @item}]
      }
    }

    caller =
      create_pipeline(tenant, %{
        name: "Parts API #{System.unique_integer([:positive])}",
        priority: 50,
        implementation: [call]
      })

    wrapper =
      create_pipeline(tenant, %{
        name: "Context #{System.unique_integer([:positive])}",
        priority: 10,
        implementation: [%{"id" => "continue", "plugin" => "continue"}]
      })

    exchange =
      create_http_exchange(tenant, %{url: "https://parts-#{tenant.id}.example.com/parts/#{@item}"})

    # What the proxy recorded: the caller's Call step, with what it passed
    # and what it ran of the callee.
    record(tenant, caller, exchange, [
      %{
        "id" => "get-part",
        "path" => "implementation/0",
        "plugin" => "call",
        "outcome" => "called",
        "summary" => %{"pipeline_id" => callee.id},
        "inputs" => %{"item_number" => @item},
        "calls" => [
          %{"id" => "found", "path" => "implementation/0", "outcome" => "branched", "branch" => 0}
        ]
      }
    ])

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     user: user,
     caller: caller,
     callee: callee,
     wrapper: wrapper,
     exchange: exchange}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          host_pattern: "parts-#{tenant.id}.example.com",
          priority: 100,
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp record(tenant, pipeline, exchange, steps) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      summary: %{"steps" => steps},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  # The queries `pid` runs on table `source` while `fun` runs.
  defp count_queries(pid, source, fun) do
    test_pid = self()
    handler = "flow-query-count-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera_proxy, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == pid and metadata[:source] == source, do: send(test_pid, {:counted, handler})
      end,
      nil
    )

    try do
      fun.()
      count_received(handler, 0)
    after
      :telemetry.detach(handler)
    end
  end

  defp count_received(handler, n) do
    receive do
      {:counted, ^handler} -> count_received(handler, n + 1)
    after
      50 -> n
    end
  end

  # Configuration previews on the exchange: nothing to switch to.
  defp preview(_view, _id \\ "pipeline-flow"), do: :ok

  test "a Try fades with a step of it that ran only when nothing in it ran", %{
    conn: conn,
    tenant: tenant,
    exchange: exchange
  } do
    pipeline =
      create_pipeline(tenant, %{
        name: "Rates #{System.unique_integer([:positive])}",
        implementation: [
          %{
            "type" => "try",
            "id" => "try-carrier",
            "steps" => [
              %{
                "id" => "stamp",
                "plugin" => "rewrite",
                "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-a" => "1"}}]}
              }
            ],
            "catches" => [
              %{
                "errors" => ["*"],
                "then" => "continue",
                "steps" => [
                  %{"id" => "fallback", "plugin" => "respond", "settings" => %{"status" => 200}}
                ]
              }
            ]
          }
        ]
      })

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")

    assert has_element?(view, "[id='pipeline-flow-node-implementation/0']")

    refute has_element?(
             view,
             "[id='pipeline-flow-node-implementation/0'].alternera-flow-node-idle"
           )

    assert has_element?(
             view,
             "[id^='pipeline-flow-node-implementation/0/'].alternera-flow-node-idle"
           )
  end

  test "a response only a dry-run step would make says it is the recorded one", %{
    conn: conn,
    tenant: tenant,
    exchange: exchange
  } do
    pipeline =
      create_pipeline(tenant, %{
        name: "Rates #{System.unique_integer([:positive])}",
        implementation: [
          %{
            "id" => "carrier",
            "plugin" => "request",
            "settings" => %{
              "method" => "GET",
              "url" => "https://carrier.example/rates",
              "proxy_user_id" => create_proxy_user(tenant, %{pipelines_may_act_as: true}).id,
              "targets" => [%{"output" => "status", "to" => %{"in" => "response_status"}}]
            }
          }
        ]
      })

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")

    assert has_element?(view, "#pipeline-flow-response-recorded", "recorded")

    plain = create_pipeline(tenant, %{name: "Plain #{System.unique_integer([:positive])}"})
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{plain}/flow?exchange=#{exchange.id}")

    refute has_element?(view, "#pipeline-flow-response-recorded")
  end

  describe "a called pipeline opened from its caller" do
    test "is dry-run as the call runs it, with the inputs the call passed", %{
      conn: conn,
      callee: callee,
      exchange: exchange
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{callee}/flow?exchange=#{exchange.id}")
      preview(view)

      # item_number came from the recorded Call: the choice takes its branch.
      assert has_element?(
               view,
               "[id='pipeline-flow-node-implementation/0'] .alternera-pill",
               "branch 1"
             )

      refute has_element?(
               view,
               "[id='pipeline-flow-node-implementation/0/otherwise/0'] .alternera-pill"
             )

      assert has_element?(
               view,
               "[id='pipeline-flow-node-implementation/0/otherwise/0'].alternera-flow-node-idle"
             )
    end

    test "its Request end shows the parameters the call passed, and its Response end what it wrote",
         %{conn: conn, callee: callee, exchange: exchange} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{callee}/flow?exchange=#{exchange.id}")
      preview(view)

      render_hook(view, "select_node", %{"path" => "request"})
      assert has_element?(view, "#pipeline-flow-inputs", "Into the pipeline")

      # The editor's Inputs block: run as a call, with the value recorded.
      assert has_element?(view, "#pipeline-flow-pipeline-preview-as-call[checked]")

      assert has_element?(
               view,
               "#pipeline-flow-pipeline-preview-param-item_number-value[value='#{@item}']"
             )

      assert has_element?(view, "#pipeline-flow-pipeline-preview-param-item_number", "recorded")

      render_hook(view, "select_node", %{"path" => "response"})
      assert has_element?(view, "#pipeline-flow-outputs", "Out of the pipeline")
      refute has_element?(view, "#pipeline-flow-inputs")
    end

    test "its Request end's inputs can be changed for the preview, as in the editor", %{
      conn: conn,
      callee: callee,
      exchange: exchange
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{callee}/flow?exchange=#{exchange.id}")
      preview(view)
      render_hook(view, "select_node", %{"path" => "request"})

      branch = "[id='pipeline-flow-node-implementation/0'] .alternera-pill"
      assert has_element?(view, branch, "branch 1")

      # Another item number: the dry run runs again and takes the otherwise.
      view
      |> form("#pipeline-flow-pipeline-preview-inputs-form", %{
        "inputs" => %{"call" => %{"item_number" => "42"}}
      })
      |> render_change()

      render_async(view)
      refute has_element?(view, branch, "branch 1")

      assert has_element?(
               view,
               "#pipeline-flow-pipeline-preview-param-item_number[data-edited='true']"
             )

      # Back to the recorded value.
      view |> element("#pipeline-flow-pipeline-preview-inputs-reset") |> render_click()
      render_async(view)
      assert has_element?(view, branch, "branch 1")
      refute has_element?(view, "#pipeline-flow-pipeline-preview-inputs-reset")
    end

    test "its Request end lists the context the steps read, to fill or add to", %{
      conn: conn,
      callee: callee,
      wrapper: wrapper,
      exchange: exchange
    } do
      # The wrapper around it declares what the step reads.
      wrapper
      |> Ash.Changeset.for_update(:update, %{
        context: [%{"name" => "tier", "type" => "text"}]
      })
      |> Ash.update!(authorize?: false, tenant: wrapper.tenant_id)

      [choice] = callee.implementation
      [branch] = choice["branches"]
      [respond] = branch["steps"]
      respond = put_in(respond, ["settings", "body"], "${context.tier}")
      choice = Map.put(choice, "branches", [Map.put(branch, "steps", [respond])])

      callee =
        callee
        |> Ash.Changeset.for_update(:update, %{implementation: [choice]})
        |> Ash.update!(authorize?: false, tenant: callee.tenant_id)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{callee}/flow?exchange=#{exchange.id}")
      preview(view)
      render_hook(view, "select_node", %{"path" => "request"})

      assert has_element?(view, "#pipeline-flow-pipeline-preview-context-0[data-context='tier']")

      view |> element("#pipeline-flow-pipeline-preview-context-add") |> render_click()
      assert has_element?(view, "#pipeline-flow-pipeline-preview-context-1-name")

      view |> element("#pipeline-flow-pipeline-preview-context-0-remove") |> render_click()
      refute has_element?(view, "#pipeline-flow-pipeline-preview-context-1")
      refute has_element?(view, "[data-context='tier']")

      # A value typed in goes to the run as the context.
      view
      |> form("#pipeline-flow-pipeline-preview-inputs-form", %{
        "inputs" => %{"context" => %{"0" => %{"name" => "tier", "value" => "gold"}}}
      })
      |> render_change()

      render_async(view)
      flow = :sys.get_state(view.pid).socket.assigns.flow
      assert [%{"name" => "tier", "value" => "gold"}] = flow.preview.edit.context

      assert {%{context: %{"tier" => "gold"}}, _sample} =
               FlowInputs.run_values(
                 flow,
                 FlowState.preview_pipeline(flow),
                 nil
               )
    end

    test "the sampling of the preview is the flow's own, kept across exchanges", %{
      conn: conn,
      callee: callee,
      exchange: exchange,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{callee}/flow?exchange=#{exchange.id}")
      preview(view)

      render_hook(view, "preview_sampling", %{
        "sampling" => %{"enabled" => "true", "max_items" => "7", "max_kb" => "nope"}
      })

      render_async(view)
      flow = :sys.get_state(view.pid).socket.assigns.flow
      assert %{enabled: true, max_items: 7} = flow.preview.edit.sampling
      assert flow.preview.edit.sampling.max_kb > 0

      render_hook(view, "preview_full_body", %{})
      render_async(view)
      flow = :sys.get_state(view.pid).socket.assigns.flow
      assert flow.preview.full_ran?
      refute flow.preview.edit.full?

      # Read again (another exchange, or the same): the edits go, the sampling stays.
      reloaded = FlowState.set_preview_source(flow, "opened", user)
      assert reloaded.preview.edit.sampling.max_items == 7
      assert reloaded.preview.edit.call == %{}
    end

    test "the ends show the exchange without its Actions menu", %{
      conn: conn,
      callee: callee,
      exchange: exchange
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{callee}/flow?exchange=#{exchange.id}")
      preview(view)

      for side <- ["request", "response"] do
        render_hook(view, "select_node", %{"path" => side})
        assert has_element?(view, "#pipeline-flow-exchange[data-side='#{side}']")
        refute has_element?(view, "#pipeline-flow-exchange [id^='actions_dropdown_']")
      end
    end

    test "is what the caller's flow shows of it inside its Call step", %{
      conn: conn,
      caller: caller,
      exchange: exchange
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{caller}/flow?exchange=#{exchange.id}")
      view |> element("#pipeline-flow-calls") |> render_click()
      preview(view)

      assert has_element?(
               view,
               "[id='pipeline-flow-node-c0:implementation/0'] .alternera-pill",
               "branch 1"
             )
    end
  end

  describe "a Call step on the canvas" do
    test "names its callee as a link to the callee's flow", %{
      conn: conn,
      caller: caller,
      callee: callee,
      exchange: exchange
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{caller}/flow?exchange=#{exchange.id}")

      assert has_element?(
               view,
               ~s([id='pipeline-flow-callee-implementation/0'][href="/pipelines/#{callee.id}/flow?exchange=#{exchange.id}"][data-workbench-open="pipeline-flow:#{callee.id}?exchange=#{exchange.id}"]),
               callee.name
             )

      # The node itself is still picked as before: a plain box, as it holds
      # a link, whose name is the button that picks it, the link outside it.
      node = ~s([data-flow-node="implementation/0"])
      refute has_element?(view, node <> "[role]")
      assert has_element?(view, node <> " > button[data-flow-node-pick]")
      refute has_element?(view, node <> " button[data-flow-node-pick] a")

      assert has_element?(
               view,
               node <>
                 " > .alternera-flow-node-summary > a[id='pipeline-flow-callee-implementation/0']"
             )

      render_hook(view, "select_node", %{"path" => "implementation/0"})
      assert has_element?(view, "#pipeline-flow-details", "Calls")
    end
  end

  describe "a Call step's editor" do
    test "lists the pipelines as they are when the edit starts", %{
      conn: conn,
      tenant: tenant,
      caller: caller
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{caller}/flow")
      # Drawn locked first: the editor's list is read then.
      render_hook(view, "select_node", %{"path" => "implementation/0"})

      fresh = create_pipeline(tenant, %{name: "Fresh #{System.unique_integer([:positive])}"})

      view |> element("#pipeline-flow-mode-executions") |> render_click()
      view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
      render_hook(view, "select_node", %{"path" => "implementation/0"})

      assert has_element?(view, "#pipeline-flow-step-editor option[value='#{fresh.id}']")
    end
  end

  describe "FlowState.outcomes/1 of a dry run" do
    test "a step listed once per phase shows the phase that did something" do
      state = %{
        details_tab: :configuration,
        pipeline: %{id: Ecto.UUID.generate()},
        wrappers: [],
        calls: %{},
        preview: %{
          executions: [],
          dry:
            {:ok,
             %{
               request_outcomes: [%{path: "before/0", outcome: "applied"}],
               bodies: %{response: %{outcomes: [%{path: "before/0", outcome: "skipped"}]}}
             }}
        }
      }

      assert {%{"before/0" => %{outcome: "applied"}}, _scopes} = FlowState.outcomes(state)
    end
  end

  describe "reading as little as it needs" do
    test "a Workbench flow tab is read once when it opens", %{
      conn: conn,
      user: user,
      tenant: tenant,
      caller: caller,
      exchange: exchange
    } do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)

      once =
        count_queries(self(), "pipelines", fn ->
          {:ok, _state} = FlowState.read(caller.id, user, tenant.id, exchange: exchange.id)
        end)

      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})

      opened =
        count_queries(view.pid, "pipelines", fn ->
          render_hook(view, "open", %{
            "item" => "pipeline-flow:#{caller.id}?exchange=#{exchange.id}"
          })
        end)

      assert opened <= once
    end
  end

  describe "every way out of a flow keeps its exchange" do
    test "the page: a Call step's callee and a wrapper", %{
      conn: conn,
      caller: caller,
      callee: callee,
      wrapper: wrapper,
      exchange: exchange
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{caller}/flow?exchange=#{exchange.id}")
      ex = exchange.id

      # A step's Call link.
      render_hook(view, "select_node", %{"path" => "implementation/0"})

      assert has_element?(
               view,
               ~s(#pipeline-flow-details a[href="/pipelines/#{callee.id}/flow?exchange=#{ex}"][data-workbench-open="pipeline-flow:#{callee.id}?exchange=#{ex}"])
             )

      # A wrapper's name and a callee's name in their frames.
      view |> element("#pipeline-flow-wrappers") |> render_click()
      view |> element("#pipeline-flow-calls") |> render_click()

      assert has_element?(
               view,
               ~s(#pipeline-flow-frame-w0 a[data-workbench-open="pipeline-flow:#{wrapper.id}?exchange=#{ex}"])
             )

      assert has_element?(
               view,
               ~s(#pipeline-flow-frame-c0 a[data-workbench-open="pipeline-flow:#{callee.id}?exchange=#{ex}"])
             )
    end

    test "the Workbench tab: a link opened from it", %{
      conn: conn,
      caller: caller,
      callee: callee,
      exchange: exchange
    } do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)
      ex = exchange.id

      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:#{caller.id}?exchange=#{ex}"})

      # The callee opened from it previews the same exchange.
      render_hook(view, "open", %{"item" => "pipeline-flow:#{callee.id}?exchange=#{ex}"})
      canvas = Workbench.item_dom_id("pipeline-flow:#{callee.id}") <> "-flow"
      preview(view, canvas)

      assert has_element?(view, "##{canvas}-preview-bar", "Linked exchange")

      assert has_element?(
               view,
               "[id='#{canvas}-node-implementation/0'] .alternera-pill",
               "branch 1"
             )
    end
  end

  describe "PreviewSetup.call_values/2" do
    test "a pipeline that declares parameters runs as a call with their values" do
      fields = [%{name: "item_number", value: @item, source: :recorded}]

      assert PreviewSetup.call_values(fields, %{parameters: [%{"name" => "item_number"}]}) == %{
               "item_number" => @item
             }
    end

    test "one that reads inputs runs as a call when a recorded call passed them" do
      assert PreviewSetup.call_values([%{name: "a", value: "1", source: :recorded}], %{
               parameters: []
             }) ==
               %{"a" => "1"}

      assert PreviewSetup.call_values([%{name: "a", value: nil, source: :none}], %{parameters: []}) ==
               nil
    end
  end

  describe "PreviewSetup's inputs as the Request end lists them" do
    test "recorded_context/3: what the wrappers wrote, shown as recorded", %{
      tenant: tenant,
      user: user
    } do
      inputs = %{
        way_in: [
          %{id: "w", name: "Context", steps: [%{"context" => %{"region" => "eu", "n" => 3}}]}
        ]
      }

      assert PreviewSetup.recorded_context(inputs, user, tenant.id) == %{
               "region" => "eu",
               "n" => "3"
             }

      assert PreviewSetup.recorded_context(%{way_in: []}, user, tenant.id) == %{}
    end

    test "context_values/2 types a value as the wrapper declares it" do
      declared = [%{"name" => "n", "type" => "number"}]

      assert PreviewSetup.context_values(%{"n" => "3", "region" => "eu"}, declared) == %{
               "n" => 3,
               "region" => "eu"
             }
    end

    test "input_rows/3: the variables a run begins with, by group", %{tenant: tenant, user: user} do
      inputs = %{
        start: [%{name: "order", value: "7", state: :ok, by: "Context"}],
        inner: [%{name: "found", value: true, state: :ok}],
        marks: %{}
      }

      assert [
               %{group: :start, name: "order", text: "7", by: "Context"},
               %{group: :inner, name: "found", text: "true"}
             ] = PreviewSetup.input_rows(inputs, user, tenant.id)
    end
  end
end
