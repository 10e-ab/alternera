defmodule AlterneraProxyWeb.PipelinesLive.FlowCallInputsTest do
  @moduledoc """
  The inputs a dry run's Call, For each and Script steps passed, on their boxes
  (`FlowCallInputs`): selected or not, whatever Inline diff says, masked for
  the viewer, a called pipeline's under the paths its frame is drawn at, and
  only in Configuration and Executions.

  async: false — the LiveView process reads the application-wide settings
  cache, which holds the tenant's masking.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.PipelinesLive.FlowCallInputs

  @secret "s3cr3t-value"
  @box "pipeline-flow-node-implementation/0-inputs"

  setup do
    tenant = create_tenant(%{mask_headers: ["item_number"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    exchange = create_http_exchange(tenant, %{url: "https://inputs-#{tenant.id}.example.com/a"})

    {:ok, tenant: tenant, exchange: exchange}
  end

  defp pipeline(tenant, name, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "#{name}-#{System.unique_integer([:positive])}.example.com",
          priority: 100
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp callee(tenant, steps \\ nil) do
    pipeline(tenant, "callee", %{
      parameters: [
        %{"name" => "item_number", "type" => "text"},
        %{"name" => "plain", "type" => "text"}
      ],
      implementation:
        steps || [%{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}]
    })
  end

  # An iteration cannot answer the request: a For each's callee returns.
  defp returning(tenant),
    do: callee(tenant, [%{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "x"}}])

  defp call(id, callee, inputs),
    do: %{
      "id" => id,
      "plugin" => "call",
      "settings" => %{"pipeline_id" => callee.id, "inputs" => inputs}
    }

  defp inputs,
    do: [
      %{"name" => "item_number", "value" => @secret},
      %{"name" => "plain", "value" => "shown"}
    ]

  defp caller(tenant, implementation, attrs \\ %{}) do
    host = "inputs-#{tenant.id}.example.com"

    pipeline(
      tenant,
      "caller",
      Map.merge(%{host_pattern: host, priority: 90, implementation: implementation}, attrs)
    )
  end

  defp open(conn, tenant, pipeline, exchange, role \\ "tenant_admin") do
    {:ok, view, _html} =
      conn
      |> log_in_user(MaskingFixtures.member(tenant, role))
      |> live(~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")

    render_async(view)
    view
  end

  defp list_step,
    do: %{
      "id" => "set-list",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return json.decode('[1,2,3]')",
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "list"}}]
      }
    }

  defp for_each(callee, inputs),
    do: %{
      "id" => "loop",
      "plugin" => "for_each",
      "settings" => %{
        "pipeline_id" => callee.id,
        "each" => %{"in" => "vars", "name" => "list"},
        "inputs" => inputs,
        "targets" => []
      }
    }

  # A callee of a script returns: `pipeline.call` cannot answer the request.
  defp script(source),
    do: %{
      "id" => "run",
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source}
    }

  describe "on the canvas" do
    test "an unselected Call step shows what it passed", ctx do
      caller = caller(ctx.tenant, [call("get", callee(ctx.tenant), inputs())])
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='#{@box}-plain']", "plain")
      assert has_element?(view, "[id='#{@box}-plain']", "shown")
    end

    test "they stay with Inline diff off and leave the selected card", ctx do
      caller = caller(ctx.tenant, [call("get", callee(ctx.tenant), inputs())])
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      render_hook(view, "select_node", %{"path" => "implementation/0"})
      refute has_element?(view, "[data-flow-result]", "Inputs")

      view |> element("#pipeline-flow-results") |> render_click()
      assert has_element?(view, "[id='#{@box}-plain']", "shown")
    end

    test "a value the viewer may not see stays masked, its title too", ctx do
      caller = caller(ctx.tenant, [call("get", callee(ctx.tenant), inputs())])
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange, "log_viewer")

      assert has_element?(view, "[id='#{@box}-item_number']", DataMasker.mask_value())
      refute has_element?(view, "[id='#{@box}-item_number']", @secret)
      refute render(view) =~ @secret
    end

    test "the whole value is in the title, a long one cut on the box", ctx do
      long = String.duplicate("x", 300)
      inputs = [%{"name" => "plain", "value" => long}]
      caller = caller(ctx.tenant, [call("get", callee(ctx.tenant), inputs)])
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='#{@box}-plain'][title='plain = #{long}']")
      refute has_element?(view, "[id='#{@box}-plain']", long)
    end

    test "a Call step inside a drawn callee shows them at its scoped path", ctx do
      inner = callee(ctx.tenant)

      middle =
        pipeline(ctx.tenant, "middle", %{
          implementation: [call("deep", inner, [%{"name" => "plain", "value" => "nested"}])]
        })

      caller = caller(ctx.tenant, [call("get", middle, [])])
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      nested = "[id^='pipeline-flow-node-c'][id$=':implementation/0-inputs-plain']"
      refute has_element?(view, nested)

      view |> element("#pipeline-flow-calls") |> render_click()
      assert has_element?(view, nested, "nested")
    end

    test "a For each shows its shared inputs and how many items", ctx do
      caller =
        caller(
          ctx.tenant,
          [for_each(returning(ctx.tenant), [%{"name" => "plain", "value" => "s"}])],
          %{before: [list_step()]}
        )

      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='#{@box}-plain']", "s")
      assert has_element?(view, "[id='#{@box}-items']", "3 items")
    end

    test "a For each shows no time of its own: it is on the steps it called", ctx do
      caller =
        caller(ctx.tenant, [for_each(returning(ctx.tenant), [])], %{before: [list_step()]})

      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='#{@box}-items']", "3 items")
      refute has_element?(view, ~s|[data-flow-node="implementation/0"]|, "µs")
    end

    test "a Script's box names the pipeline it calls by name, not by id", ctx do
      target = returning(ctx.tenant)

      caller =
        caller(ctx.tenant, [script(~s|pipeline.call("#{target.id}")\nreturn "done"|)])

      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, ~s|[data-flow-node="implementation/0"]|, target.name)
      refute has_element?(view, ~s|[data-flow-node="implementation/0"]|, target.id)
    end

    test "a For each's value stays masked", ctx do
      caller =
        caller(
          ctx.tenant,
          [for_each(returning(ctx.tenant), [%{"name" => "item_number", "value" => @secret}])],
          %{before: [list_step()]}
        )

      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange, "log_viewer")

      assert has_element?(view, "[id='#{@box}-item_number']", DataMasker.mask_value())
      refute render(view) =~ @secret
    end

    test "a Call step that passed nothing has none", ctx do
      caller = caller(ctx.tenant, [call("get", callee(ctx.tenant), [])])
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='pipeline-flow-node-implementation/0']")
      refute has_element?(view, "[id='#{@box}']")
    end

    test "a Script shows how many calls it made and what the last one passed", ctx do
      target = returning(ctx.tenant)

      caller =
        caller(ctx.tenant, [
          script("""
          pipeline.call("#{target.id}", {plain = "first"})
          pipeline.call("#{target.id}", {plain = "second"})
          pipeline.call("#{target.id}", {plain = "third"})
          return "done"
          """)
        ])

      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='#{@box}-call-count']", "3 calls")
      assert has_element?(view, "[id='#{@box}-plain']", "third")
      refute has_element?(view, "[id='#{@box}-plain']", "first")
      refute has_element?(view, "[id='#{@box}-call-pipeline']")
    end

    test "a Script that called two pipelines names the last one", ctx do
      one = returning(ctx.tenant)
      two = returning(ctx.tenant)

      caller =
        caller(ctx.tenant, [
          script("""
          pipeline.call("#{one.id}", {plain = "a"})
          pipeline.call("#{two.id}", {plain = "b"})
          return "done"
          """)
        ])

      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='#{@box}-call-count']", "2 calls")
      assert has_element?(view, "[id='#{@box}-call-pipeline']", two.name)
      assert has_element?(view, "[id='#{@box}-plain']", "b")
    end

    test "a Script's call with no inputs still counts", ctx do
      target = returning(ctx.tenant)

      caller =
        caller(ctx.tenant, [
          script(~s|pipeline.call("#{target.id}")\nreturn "done"|)
        ])

      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='#{@box}-call-count']", "1 call")
      refute has_element?(view, "[id='#{@box}'] .alternera-pill")
    end

    test "a failed call a Script caught counts once, however many steps it ran", ctx do
      failing =
        callee(ctx.tenant, [
          %{
            "id" => "note",
            "plugin" => "script",
            "settings" => %{"language" => "lua", "source" => "return 'x'"}
          },
          %{"id" => "stop", "plugin" => "fail", "settings" => %{"message" => "no"}}
        ])

      caller =
        caller(ctx.tenant, [
          script("""
          pcall(function() pipeline.call("#{failing.id}", {plain = "tried"}) end)
          return "done"
          """)
        ])

      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='#{@box}-call-count']", "1 call")
      assert has_element?(view, "[id='#{@box}-plain']", "tried")
    end

    test "a Script that called nothing draws nothing", ctx do
      caller = caller(ctx.tenant, [script(~s|return "done"|)])
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      assert has_element?(view, "[id='pipeline-flow-node-implementation/0']")
      refute has_element?(view, "[id='#{@box}']")
    end

    test "a Script's secret stays out of the whole render, title included", ctx do
      target = returning(ctx.tenant)

      caller =
        caller(ctx.tenant, [
          script("""
          pipeline.call("#{target.id}", {item_number = "#{@secret}", plain = "shown"})
          return "done"
          """)
        ])

      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange, "log_viewer")

      assert has_element?(view, "[id='#{@box}-item_number']", DataMasker.mask_value())
      assert has_element?(view, "[id='#{@box}-call-count']", "1 call")
      refute render(view) =~ @secret
    end

    test "a Script inside a drawn callee shows them at its scoped path", ctx do
      inner = returning(ctx.tenant)

      middle =
        pipeline(ctx.tenant, "middle", %{
          # Writing a variable keeps it in the head phase, where the Call runs.
          implementation: [
            ~s|pipeline.call("#{inner.id}", {plain = "nested"})\nreturn "done"|
            |> script()
            |> put_in(["settings", "targets"], [
              %{"output" => "body", "to" => %{"in" => "vars", "name" => "done"}}
            ])
          ]
        })

      caller = caller(ctx.tenant, [call("get", middle, [])])
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      view |> element("#pipeline-flow-calls") |> render_click()

      nested = "[id^='pipeline-flow-node-c'][id$=':implementation/0-inputs"
      assert has_element?(view, nested <> "-plain']", "nested")
      assert has_element?(view, nested <> "-call-count']", "1 call")
    end

    test "a Script a For each runs adds its runs' calls at the callee's path", ctx do
      inner = returning(ctx.tenant)

      looped =
        pipeline(ctx.tenant, "looped", %{
          implementation: [
            ~s|pipeline.call("#{inner.id}", {plain = "looped"})\nreturn "done"|
            |> script()
            |> put_in(["settings", "targets"], [
              %{"output" => "body", "to" => %{"in" => "vars", "name" => "done"}}
            ])
          ]
        })

      caller = caller(ctx.tenant, [for_each(looped, [])], %{before: [list_step()]})
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)

      view |> element("#pipeline-flow-calls") |> render_click()

      nested = "[id^='pipeline-flow-node-c'][id$=':implementation/0-inputs"
      assert has_element?(view, nested <> "-call-count']", "3 calls")
      assert has_element?(view, nested <> "-plain']", "looped")
    end

    test "the Tests tab shows none", ctx do
      caller = caller(ctx.tenant, [call("get", callee(ctx.tenant), inputs())])
      view = open(ctx.conn, ctx.tenant, caller, ctx.exchange)
      assert has_element?(view, "[id='#{@box}']")

      view |> element("#pipeline-flow-mode button[phx-value-tab='tests']") |> render_click()
      refute has_element?(view, "[id='#{@box}']")
    end
  end

  describe "build/2" do
    test "a callee's Call comes under its frame's scope; one no frame draws is left out" do
      result = %{
        request_outcomes: [
          %{
            path: "a",
            plugin: "call",
            inputs: %{"x" => "1"},
            calls: [%{path: "in", inputs: %{"y" => "2"}}]
          },
          %{
            path: "b",
            plugin: "call",
            calls: [%{path: "in", inputs: %{"z" => "3"}}]
          }
        ]
      }

      built = FlowCallInputs.build(result, %{"a" => %{scope: "c0"}})

      assert [%{name: "x"}] = built["a"].inputs
      assert [%{name: "y"}] = built["c0:in"].inputs
      assert Map.keys(built) |> Enum.sort() == ["a", "c0:in"]
    end

    test "a For each's iterations give no box of their own; what ran in them is found" do
      result = %{
        request_outcomes: [
          %{
            path: "framed",
            plugin: "for_each",
            summary: %{items: 2},
            inputs: %{"s" => "1"},
            calls: [
              %{
                path: "framed",
                inputs: %{"s" => "1", "item" => 0},
                calls: [%{path: "in", inputs: %{"i" => "first"}}]
              },
              %{
                path: "framed",
                inputs: %{"s" => "1", "item" => 1},
                calls: [%{path: "in", inputs: %{"i" => "last"}}]
              }
            ]
          },
          %{
            path: "held",
            plugin: "for_each",
            summary: %{items: 1},
            calls: [
              %{path: "held", calls: [%{path: "held/each/0", inputs: %{"j" => "inline"}}]}
            ]
          }
        ]
      }

      built = FlowCallInputs.build(result, %{"framed" => %{scope: "c0"}})

      assert %{items: 2, inputs: [%{name: "s"}]} = built["framed"]
      assert [%{name: "i", text: "last"}] = built["c0:in"].inputs
      assert [%{name: "j"}] = built["held/each/0"].inputs
      refute Map.has_key?(built, "c0:framed")
      assert %{items: 1, inputs: []} = built["held"]
    end

    test "a Script's box is its own: the last call's inputs, the runs' calls added up" do
      call = fn id, name, inputs ->
        %{path: "s", summary: %{pipeline_id: id, pipeline_name: name}, inputs: inputs}
      end

      script = fn calls -> %{path: "s", plugin: "script", calls: calls} end

      one_pipeline = %{
        request_outcomes: [
          script.([call.("1", "A", %{"n" => "old"}), call.("1", "A", %{"n" => "new"})])
        ]
      }

      assert %{inputs: [%{text: "new"}], calls: %{count: 2, pipeline: nil}, items: nil} =
               FlowCallInputs.build(one_pipeline, %{})["s"]

      # In a loop a step has an outcome per recorded run.
      two_runs = %{
        request_outcomes: [
          script.([call.("1", "A", %{"n" => "old"})]),
          script.([call.("2", "B", %{})])
        ]
      }

      assert %{inputs: [], calls: %{count: 2, pipeline: "B"}} =
               FlowCallInputs.build(two_runs, %{})["s"]
    end

    test "what a Script's callee ran has no box, even with a frame at its path" do
      result = %{
        request_outcomes: [
          %{
            path: "s",
            plugin: "script",
            calls: [
              %{path: "s", summary: %{}, calls: [%{path: "in", inputs: %{"y" => "2"}}]}
            ]
          }
        ]
      }

      built = FlowCallInputs.build(result, %{"s" => %{scope: "c0"}})

      assert Map.keys(built) == ["s"]
      assert %{inputs: [], calls: %{count: 1}} = built["s"]
    end

    test "one entry for a step with an outcome per phase, text as the box shows it" do
      step = %{path: "a", inputs: %{"b" => "two", "a" => 1, "c" => %{"k" => "v"}}}

      assert %{"a" => %{inputs: inputs, more: 0, more_title: "", items: nil}} =
               FlowCallInputs.build(%{request_outcomes: [step, step]}, %{})

      assert Enum.map(inputs, &{&1.name, &1.text}) ==
               [{"a", "1"}, {"b", "two"}, {"c", ~s({"k":"v"})}]
    end

    test "a box shows the first few and says how many more" do
      inputs = Map.new(1..9, &{"n#{&1}", String.duplicate("x", 200)})

      assert %{"a" => entry} =
               FlowCallInputs.build(%{request_outcomes: [%{path: "a", inputs: inputs}]}, %{})

      assert length(entry.inputs) == FlowCallInputs.box_inputs()
      assert entry.more == 9 - FlowCallInputs.box_inputs()
      assert entry.more_title =~ "n9 = x"

      assert String.ends_with?(hd(entry.inputs).text, "…")
      assert hd(entry.inputs).title == "n1 = " <> String.duplicate("x", 200)
    end

    test "nothing for steps that passed nothing" do
      result = %{request_outcomes: [%{path: "a", inputs: %{}}, %{path: "b", outcome: :applied}]}
      assert FlowCallInputs.build(result, %{}) == %{}
    end

    test "a For each that shares nothing still counts its items" do
      result = %{request_outcomes: [%{path: "a", plugin: "for_each", summary: %{items: 3}}]}

      assert %{"a" => %{inputs: [], more: 0, items: 3}} = FlowCallInputs.build(result, %{})
    end
  end

  test "Preview.mask/3 masks a For each's inputs in a called pipeline", ctx do
    masked =
      %{
        id: "p",
        name: "p",
        tenant_id: ctx.tenant.id,
        host_pattern: "a.example.com",
        conditions: [],
        on_receive: []
      }
      |> Preview.run(ctx.exchange)
      |> Map.put(:request_outcomes, [
        %{
          path: "a",
          calls: [%{path: "loop", inputs: %{"item_number" => @secret, "plain" => "p"}}]
        }
      ])
      |> Preview.mask(ctx.tenant.id)

    assert [%{calls: [%{inputs: inputs}]}] = masked.request_outcomes
    assert inputs["item_number"] == DataMasker.mask_value()
    assert inputs["plain"] == "p"
  end
end
