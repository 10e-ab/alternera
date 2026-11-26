defmodule AlterneraProxyWeb.PipelinesLive.FlowPrivateTest do
  @moduledoc """
  A private pipeline in the flow view (`Pipelines.Private`): no request
  reaches it, Call steps run it. The flow draws it as a call: a dashed
  frame and a Private band naming how many pipelines call it, its callers
  under the Pipeline card, Call in and Return ends, its parameters in the
  Match box's place, and the last call into it to preview against
  (`LastMatch.fetch_call/4`).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelinesLive.LastMatch

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-private-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    private =
      create_pipeline(tenant, %{
        name: "Part #{System.unique_integer([:positive])}",
        private: true,
        parameters: [%{"name" => "item_number", "type" => "text", "required" => true}],
        implementation: [
          %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
        ]
      })

    caller =
      create_pipeline(tenant, %{
        name: "Parts API #{System.unique_integer([:positive])}",
        implementation: [
          %{
            "id" => "get-part",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => private.id,
              "inputs" => [%{"name" => "item_number", "value" => "42"}]
            }
          }
        ]
      })

    {:ok,
     conn: log_in_user(conn, user), user: user, tenant: tenant, private: private, caller: caller}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          host_pattern: "private-#{tenant.id}.example.com",
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # An execution of `pipeline` on a new exchange, with `steps` recorded.
  defp record(tenant, pipeline, steps) do
    exchange = create_http_exchange(tenant, %{url: "https://private-#{tenant.id}.example.com/p"})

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

    exchange
  end

  defp call_step(callee_id),
    do: %{
      "id" => "get-part",
      "path" => "implementation/0",
      "plugin" => "call",
      "outcome" => "called",
      "summary" => %{"pipeline_id" => callee_id},
      "inputs" => %{"item_number" => "42"}
    }

  test "a private pipeline is drawn as a call, framed, with its callers", %{
    conn: conn,
    private: private,
    caller: caller
  } do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{private}/flow")

    assert has_element?(view, "#pipeline-flow[data-private='true']")
    assert has_element?(view, "#pipeline-flow-private", "Private")
    assert has_element?(view, "#pipeline-flow-private-callers", "Called by 1 pipeline")

    assert has_element?(
             view,
             ~s|#pipeline-flow-called-by-#{caller.id}[href="/pipelines/#{caller.id}/flow"]|,
             caller.name
           )

    assert has_element?(view, "#pipeline-flow-node-request", "Call in")
    assert has_element?(view, "#pipeline-flow-call-params", "1 parameter")
    assert has_element?(view, "#pipeline-flow-node-response", "Return")
    assert has_element?(view, "#pipeline-flow-node-match", "Parameters")
    assert has_element?(view, "#pipeline-flow-param-item_number", "required")
    # Nothing of matching: no Match box, no priority, no wrappers note.
    refute has_element?(view, "#pipeline-flow-node-match", "Match")
    refute has_element?(view, "#pipeline-flow-node-pipeline", "Priority")
    refute has_element?(view, "#pipeline-flow-no-wrappers")
  end

  test "a Script calling through pcall is a caller, and its step links the callee", %{
    conn: conn,
    tenant: tenant,
    private: private
  } do
    script =
      create_pipeline(tenant, %{
        name: "Scripted #{System.unique_integer([:positive])}",
        implementation: [
          %{
            "id" => "costs",
            "plugin" => "script",
            "settings" => %{
              "language" => "lua",
              "source" =>
                ~s|local ok, r = pcall(pipeline.call, "#{private.name}", {item_number = "1"})\n| <>
                  ~s|pcall(pipeline.call, "nobody")\nreturn "x"|
            }
          }
        ]
      })

    {:ok, callee, _html} = live(conn, ~p"/pipelines/#{private.id}/flow")
    assert has_element?(callee, "#pipeline-flow-called-by-#{script.id}")

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{script.id}/flow")
    # The canvas links each callee it knows and names the one it does not.
    assert has_element?(
             view,
             ~s|#pipeline-flow-node-implementation\\/0 a#pipeline-flow-script-callee-implementation\\/0-0[href^="/pipelines/#{private.id}/flow"][data-workbench-open^="pipeline-flow:#{private.id}"]|,
             private.name
           )

    assert has_element?(view, "#pipeline-flow-node-implementation\\/0 .font-mono", "nobody")
    refute has_element?(view, "#pipeline-flow-script-callee-implementation\\/0-1")

    # Each callee has a line of its own, out of the two-line summary, whose
    # clamp hid every callee after the first.
    callees = "#pipeline-flow-script-callees-implementation\\/0"
    assert has_element?(view, "#{callees} a#pipeline-flow-script-callee-implementation\\/0-0")
    assert has_element?(view, "#{callees} .font-mono", "nobody")

    # A long list is held at a height with Show more (`ClampBox`).
    assert has_element?(
             view,
             "#pipeline-flow-script-callees-implementation\\/0-clamp[phx-hook='FlowBoxClamp'] #{callees}"
           )

    assert has_element?(
             view,
             "#pipeline-flow-script-callees-implementation\\/0-clamp [data-flow-clamp-toggle]",
             "Show more"
           )

    refute has_element?(
             view,
             "#pipeline-flow-node-implementation\\/0 .alternera-flow-node-summary",
             "nobody"
           )

    render_hook(view, "select_node", %{"path" => "implementation/0"})

    assert has_element?(view, ~s|a[href^="/pipelines/#{private.id}/flow"]|, private.name)
    assert render(view) =~ "(not found)"
  end

  test "a Script draws the pipelines it calls inside it, with its own toggle", %{
    conn: conn,
    tenant: tenant,
    private: private
  } do
    script =
      create_pipeline(tenant, %{
        name: "Scripted #{System.unique_integer([:positive])}",
        implementation: [
          %{
            "id" => "costs",
            "plugin" => "script",
            "settings" => %{
              "language" => "lua",
              "source" =>
                ~s|local ok, r = pcall(pipeline.call, "#{private.name}", {item_number = "1"})\n| <>
                  ~s|pcall(pipeline.call, "nobody")\nreturn "x"|
            }
          }
        ]
      })

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{script.id}/flow")

    # The Calls box lists the script's callee too, with Show inline.
    assert has_element?(view, "#pipeline-flow-calls-box", private.name)
    assert has_element?(view, "#pipeline-flow-calls-box button", "Show inline")

    # Only the callee that exists is drawn: one called pipeline.
    assert has_element?(view, "#pipeline-flow", "Called pipelines (1)")
    refute has_element?(view, "[id='pipeline-flow-call-body-implementation/0']")
    assert has_element?(view, "[id='pipeline-flow-call-toggle-implementation/0']")

    view |> element("#pipeline-flow-calls") |> render_click()

    assert has_element?(view, "[id='pipeline-flow-call-body-implementation/0']")
    assert has_element?(view, "[id='pipeline-flow-node-c0:implementation/0']")
    # The step keeps its links while it heads the box.
    assert has_element?(
             view,
             "[id='pipeline-flow-node-implementation/0'] a[id='pipeline-flow-script-callee-implementation/0-0']",
             private.name
           )

    view |> element("[id='pipeline-flow-call-toggle-implementation/0']") |> render_click()

    refute has_element?(view, "[id='pipeline-flow-call-body-implementation/0']")
    refute has_element?(view, "[id='pipeline-flow-node-c0:implementation/0']")
  end

  test "its Parameters box opens the parameters, with the match under them", %{
    conn: conn,
    private: private
  } do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{private}/flow")
    render_hook(view, "select_node", %{"path" => "match"})

    assert has_element?(view, "#pipeline-flow-details h2", "Parameters")
    refute has_element?(view, "#pipeline-flow-details h2", "Match")
    assert has_element?(view, "#pipeline-flow-match-heading", "Match")

    # Configuration edits: the editor's parameters panel, the declared one in it.
    assert has_element?(
             view,
             ~s|#pipeline-flow-pipeline-parameter-0-name[value="item_number"]|
           )

    assert has_element?(view, "#pipeline-flow-match-host")
  end

  test "outside edit mode, the parameters are listed with type, default and description", %{
    conn: conn,
    tenant: tenant
  } do
    private =
      create_pipeline(tenant, %{
        name: "Listed #{System.unique_integer([:positive])}",
        private: true,
        parameters: [
          %{
            "name" => "item_number",
            "type" => "text",
            "required" => true,
            "description" => "The part's number"
          },
          %{"name" => "qty", "type" => "number", "default" => 1}
        ],
        implementation: [%{"id" => "answer", "plugin" => "respond"}]
      })

    viewer = AlterneraProxy.MaskingFixtures.member(tenant, "log_viewer")
    {:ok, view, _html} = conn |> log_in_user(viewer) |> live(~p"/pipelines/#{private}/flow")
    render_hook(view, "select_node", %{"path" => "match"})

    assert has_element?(view, "#pipeline-flow-details h2", "Parameters")
    refute has_element?(view, "#pipeline-flow-pipeline-parameters")
    assert has_element?(view, "#pipeline-flow-match-param-item_number", "required")
    assert has_element?(view, "#pipeline-flow-match-param-item_number", "The part's number")
    assert has_element?(view, "#pipeline-flow-match-param-qty", "number")
    assert has_element?(view, "#pipeline-flow-match-param-qty", "Default")
  end

  # The value shown is the one the preview's call passes: typed over in
  # the Inputs, else recorded on the exchange, else the default, masked
  # as the Inputs mask it (`PreviewContextMaskingTest`).
  test "the parameters say what the preview's call passes and where it comes from", %{
    tenant: tenant,
    private: private
  } do
    field = fn name, value, source ->
      %{name: name, value: value, source: source, required?: false, type: "text", description: ""}
    end

    state = %{
      drawn_from: %{
        private: true,
        parameters: [
          %{"name" => "item_number", "type" => "text"},
          %{"name" => "qty", "type" => "number", "default" => 1},
          %{"name" => "site", "type" => "text"}
        ]
      },
      tenant_id: tenant.id,
      preview: %{
        setup: %{
          parameters: [
            field.("item_number", "A-1", :recorded),
            field.("qty", 1, :default),
            field.("site", "north", :recorded)
          ],
          inputs: %{marks: %{}}
        },
        edit: %{call: %{"site" => "south"}}
      }
    }

    by_name = Map.new(FlowComponents.call_params(state).declared, &{&1.name, &1})

    assert %{passed: "A-1", passed_from: :recorded} = by_name["item_number"]
    assert %{passed: "1", passed_from: :default} = by_name["qty"]
    assert %{passed: "south", passed_from: :edited} = by_name["site"]

    # An ordinary pipeline has none.
    assert FlowComponents.call_params(%{state | drawn_from: %{private: false}}) == nil
    assert private.private
  end

  # The flow's dry run takes the pipeline as `PreviewSetup.pipeline/2`
  # builds it; without `private` a private pipeline was previewed as one a
  # request matches, and a last step that returns without a To row failed
  # `no_response` there, where the call that runs it answers with it.
  test "the preview's pipeline says it is private, so the preview runs it as a call", %{
    private: private,
    caller: caller
  } do
    alias AlterneraProxyWeb.PipelinesLive.PreviewSetup

    assert %{private: true} = PreviewSetup.pipeline(%{}, private)
    assert %{private: false} = PreviewSetup.pipeline(%{}, caller)
    # A draft that switched it says so over what is saved.
    assert %{private: false} = PreviewSetup.pipeline(%{"private" => false}, private)
    assert PreviewSetup.call_values([], PreviewSetup.pipeline(%{}, private)) == %{}
  end

  test "an ordinary pipeline's Match box opens the match alone", %{conn: conn, caller: caller} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{caller}/flow")
    render_hook(view, "select_node", %{"path" => "match"})

    assert has_element?(view, "#pipeline-flow-details h2", "Match")
    refute has_element?(view, "#pipeline-flow-match-heading")
    refute has_element?(view, "#pipeline-flow-pipeline-parameters")
  end

  test "an ordinary pipeline keeps its request and its match", %{conn: conn, caller: caller} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{caller}/flow")

    refute has_element?(view, "#pipeline-flow[data-private]")
    refute has_element?(view, "#pipeline-flow-private")
    refute has_element?(view, "#pipeline-flow-called-by")
    assert has_element?(view, "#pipeline-flow-node-request", "Request")
    assert has_element?(view, "#pipeline-flow-node-match", "Match")
  end

  describe "the last call into it" do
    test "is the newest caller execution whose Call step ran it", %{
      tenant: tenant,
      user: user,
      private: private,
      caller: caller
    } do
      called = record(tenant, caller, [call_step(private.id)])
      # Newer, but the caller did not run the private pipeline that time.
      record(tenant, caller, [%{"id" => "other", "plugin" => "respond"}])

      assert {:ok, %{exchange_id: exchange_id}} =
               LastMatch.fetch_call(
                 to_string(private.id),
                 [to_string(caller.id)],
                 user,
                 tenant.id
               )

      assert exchange_id == called.id
      assert LastMatch.fetch_call(to_string(private.id), [], user, tenant.id) == :none
    end

    # A Script's `pipeline.call` records one entry per call under the
    # script's own entry, plugin `script`, outcome `called`.
    test "is the newest caller execution whose Script's pipeline.call ran it", %{
      tenant: tenant,
      user: user,
      private: private,
      caller: caller
    } do
      called =
        record(tenant, caller, [
          %{
            "id" => "costs",
            "path" => "implementation/0",
            "plugin" => "script",
            "outcome" => "applied",
            "calls" => [
              %{
                "id" => "costs",
                "plugin" => "script",
                "outcome" => "called",
                "summary" => %{"pipeline_id" => to_string(private.id)},
                "calls" => []
              }
            ]
          }
        ])

      assert {:ok, %{exchange_id: exchange_id}} =
               LastMatch.fetch_call(
                 to_string(private.id),
                 [to_string(caller.id)],
                 user,
                 tenant.id
               )

      assert exchange_id == called.id
    end

    test "is what the flow previews against, named a call", %{
      conn: conn,
      tenant: tenant,
      private: private,
      caller: caller
    } do
      record(tenant, caller, [call_step(private.id)])
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{private}/flow")

      assert has_element?(view, "#pipeline-flow-preview-bar", "Last call")
      refute has_element?(view, "#pipeline-flow-preview-bar", "Last match")
    end
  end

  describe "Executions, opened on a caller's exchange" do
    # The private pipeline has no execution of its own: its run is under
    # the caller's Call step, which names the revision it ran at.
    defp called_run(private, summary_extra) do
      private.id
      |> call_step()
      |> Map.update!("summary", &Map.merge(&1, summary_extra))
      |> Map.put("calls", [
        %{
          "id" => "answer",
          "path" => "implementation/0",
          "plugin" => "respond",
          "outcome" => "applied"
        }
      ])
    end

    test "pins it as Opened, not Connected, at the revision the Call step recorded", %{
      conn: conn,
      tenant: tenant,
      private: private,
      caller: caller
    } do
      exchange =
        record(tenant, caller, [called_run(private, %{"pipeline_revision" => private.revision})])

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{private}/flow?exchange=#{exchange.id}&pipeline_tab=executions")

      assert has_element?(view, "#pipeline-flow-execution-pinned", "Opened")
      refute has_element?(view, "#pipeline-flow-execution-pinned", "Connected")
      refute has_element?(view, "#pipeline-flow-recorded-gap")
    end

    test "says so when the Call step recorded no revision", %{
      conn: conn,
      tenant: tenant,
      private: private,
      caller: caller
    } do
      exchange = record(tenant, caller, [called_run(private, %{})])

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{private}/flow?exchange=#{exchange.id}&pipeline_tab=executions")

      assert has_element?(view, "#pipeline-flow-recorded-gap", "recorded before revisions")
    end
  end
end
