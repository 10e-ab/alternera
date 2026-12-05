defmodule AlterneraWeb.PipelinesLive.FlowTest do
  @moduledoc """
  The flow view: the page, `/pipelines/:id/flow`, and the Workbench's flow
  tab (`Workbench.PipelineFlowItem`). The saved pipeline's sections and
  steps as a read-only diagram, a click's step details, a Call step's link
  to the callee's flow, the wrappers drawn around it on request, and a
  redraw when the pipeline is saved.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.Changes.Meta
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Flow Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "flow_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    callee = create_pipeline(tenant, %{name: "Audit #{System.unique_integer([:positive])}"})

    pipeline =
      create_pipeline(tenant, %{
        name: "Orders #{System.unique_integer([:positive])}",
        before: [
          %{
            "type" => "choice",
            "id" => "by-method",
            "branches" => [
              %{
                "when" => [%{"type" => "method", "value" => "GET"}],
                "steps" => [%{"id" => "deny", "plugin" => "fail", "settings" => %{}}]
              }
            ],
            "otherwise" => []
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}],
        after: [
          %{"id" => "audit", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
        ]
      })

    {:ok,
     conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline, callee: callee}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          host_pattern: "flow-#{tenant.id}.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # A pipeline before `pipeline` in the cascade, on its host, that passes
  # the request on: it wraps every request `pipeline` takes.
  defp create_wrapper(tenant) do
    create_pipeline(tenant, %{
      name: "Context #{System.unique_integer([:positive])}",
      priority: 10,
      before: [%{"id" => "tag", "plugin" => "fail", "settings" => %{}}],
      implementation: [%{"id" => "continue", "type" => "continue"}]
    })
  end

  # An exchange the pipeline ran on, recorded now (so it is the last
  # match). The Preview dry-runs the pipeline on it: on a GET the choice
  # takes its branch and the deny step fails; on a POST it holds no branch,
  # the Upstream answers and After's Call runs. The recorded summary
  # stands for a wrapper's or a callee's recorded run.
  defp record_run(tenant, pipeline, method \\ "GET") do
    exchange =
      create_http_exchange(tenant, %{url: "https://flow.example.test/orders/1", method: method})

    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: "https://flow.example.test/orders/1",
      transformed_url: "https://flow.example.test/orders/1",
      conditions_matched: true,
      summary: %{
        "steps" => [
          %{
            "id" => "by-method",
            "path" => "before/0",
            "plugin" => nil,
            "type" => "choice",
            "outcome" => "branched",
            "branch" => 0,
            "summary" => %{}
          },
          %{
            "id" => "deny",
            "path" => "before/0/branch:0/0",
            "plugin" => "fail",
            "outcome" => "skipped",
            "request_body" => %{"outcome" => "responded"},
            "summary" => %{}
          },
          %{
            "id" => "upstream",
            "path" => "implementation/0",
            "plugin" => "upstream",
            "outcome" => "applied",
            "summary" => %{}
          }
        ]
      },
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)

    exchange
  end

  describe "the page" do
    test "a private pipeline's gate is its parameters, which open the match", %{
      conn: conn,
      tenant: tenant
    } do
      private = create_pipeline(tenant, %{name: "Shared", private: true})
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{private}/flow")

      assert has_element?(view, "#pipeline-flow-node-match", "Parameters")

      render_hook(view, "select_node", %{"path" => "match"})
      assert has_element?(view, "#pipeline-flow-match-host-private")
    end

    test "a picked step has a Pipeline tab beside it; a new pick shows the step again", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      pipeline_panel = "#pipeline-flow-details[aria-label='Pipeline settings']"

      render_hook(view, "select_node", %{"path" => "pipeline"})
      refute has_element?(view, "#pipeline-flow-pipeline-tabs")

      render_hook(view, "select_node", %{"path" => "after/0"})
      assert has_element?(view, "#pipeline-flow-pipeline-tabs", "Pipeline")
      assert has_element?(view, "#pipeline-flow-details", "audit")
      refute has_element?(view, pipeline_panel)

      render_click(view, "flow_pipeline_panel", %{"tab" => "pipeline"})
      assert has_element?(view, pipeline_panel)
      refute has_element?(view, "#pipeline-flow-details", "audit")

      render_hook(view, "select_node", %{"path" => "after/0"})
      assert has_element?(view, "#pipeline-flow-details", "audit")
      refute has_element?(view, pipeline_panel)
    end

    test "draws the sections, the containers' lanes and the pivot", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      assert has_element?(view, "#pipeline-flow-section-before")
      assert has_element?(view, "#pipeline-flow-section-implementation")
      assert has_element?(view, "#pipeline-flow-section-after")
      assert has_element?(view, "#pipeline-flow-section-on_error")

      assert has_element?(
               view,
               "[id='pipeline-flow-node-before/0'].alternera-flow-container",
               "Choice"
             )

      assert has_element?(
               view,
               "[id='pipeline-flow-node-before/0'] .alternera-flow-lane-label",
               "method GET"
             )

      assert has_element?(view, "[id='pipeline-flow-node-before/0/branch:0/0']", "deny")

      assert has_element?(
               view,
               "[id='pipeline-flow-node-implementation/0'].alternera-flow-node-pivot"
             )

      # Save sits in the page's bottom bar; there is no Open in editor.
      assert has_element?(view, "#pipeline-flow-actions #pipeline-flow-edit-save", "Save")
      refute has_element?(view, "#pipeline-flow-open-editor")
      assert has_element?(view, "#pipeline-flow-no-wrappers")
    end

    test "a click opens the step's details; a Call step links to the callee's flow", %{
      conn: conn,
      pipeline: pipeline,
      callee: callee
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      refute has_element?(view, "#pipeline-flow-details")
      render_hook(view, "select_node", %{"path" => "after/0"})

      assert has_element?(view, "#pipeline-flow-details", "audit")

      refute has_element?(view, "#pipeline-flow-details-edit")

      assert has_element?(view, "#pipeline-flow-details", "After · response")
      assert has_element?(view, "#pipeline-flow-details", "on failure: fail")
      # The Call step's own editor.
      assert has_element?(view, "#pipeline-flow-step-editor [data-locked='false']")

      assert has_element?(
               view,
               ~s(#pipeline-flow-details a[href="/pipelines/#{callee.id}/flow"][data-workbench-open="pipeline-flow:#{callee.id}"]),
               callee.name
             )

      view |> element("#pipeline-flow-details-close") |> render_click()
      refute has_element?(view, "#pipeline-flow-details")
    end

    test "the wrappers switch draws the pipeline inside its wrapper's Continue", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      wrapper = create_wrapper(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      assert has_element?(view, "#pipeline-flow-wrappers[aria-checked='false']")
      refute has_element?(view, "#pipeline-flow-frame-w0")

      view |> element("#pipeline-flow-wrappers") |> render_click()

      assert has_element?(view, "#pipeline-flow-frame-w0", wrapper.name)
      assert has_element?(view, "#pipeline-flow-frame-w0 .alternera-pill", "wraps")
      assert has_element?(view, "[id='pipeline-flow-node-w0:before/0']", "tag")
      # The pipeline itself sits inside the wrapper's frame, after its Continue.
      assert has_element?(
               view,
               "#pipeline-flow-frame-w0 #pipeline-flow-frame-self",
               pipeline.name
             )

      render_hook(view, "select_node", %{"path" => "w0:before/0"})
      assert has_element?(view, "#pipeline-flow-details", "tag")

      view |> element("#pipeline-flow-wrappers") |> render_click()
      refute has_element?(view, "#pipeline-flow-frame-w0")
      refute has_element?(view, "#pipeline-flow-details")
    end

    test "Preview dry-runs the pipeline on the last match, and marks the diagram", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      exchange = record_run(tenant, pipeline)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      render_hook(view, "select_node", %{"path" => "before/0/branch:0/0"})

      assert has_element?(view, "#pipeline-flow-preview", "Last match")
      assert has_element?(view, "#pipeline-flow-preview-kind", "A dry run of the saved pipeline")
      # A step inside a branch: its path has a colon of its own, which is
      # not a wrapper's scope.
      assert has_element?(view, "#pipeline-flow-details", "Before · request")
      assert has_element?(view, "#pipeline-flow-preview-steps")

      assert has_element?(
               view,
               ~s(#pipeline-flow-preview a[data-workbench-open="exchange:#{exchange.id}"])
             )

      # The diagram: what ran says so, what did not fades; the Upstream,
      # which a dry run does not call, does not.
      assert has_element?(view, "[id='pipeline-flow-node-before/0'] .alternera-pill", "branch 1")

      assert has_element?(
               view,
               "[id='pipeline-flow-node-before/0/branch:0/0'] .alternera-pill",
               "failed"
             )

      assert has_element?(view, "[id='pipeline-flow-node-after/0'].alternera-flow-node-idle")

      refute has_element?(
               view,
               "[id='pipeline-flow-node-implementation/0'].alternera-flow-node-idle"
             )

      render_hook(view, "select_node", %{"path" => "after/0"})
      assert has_element?(view, "#pipeline-flow-preview-not-run")

      render_hook(view, "select_node", %{"path" => "implementation/0"})
      assert has_element?(view, "#pipeline-flow-preview-pivot")

      # Configuration keeps the overlay: its live preview of the same run.
      view
      |> element("#pipeline-flow-mode [phx-value-tab='configuration']")
      |> render_click()

      assert has_element?(view, "[id='pipeline-flow-node-after/0'].alternera-flow-node-idle")
      assert has_element?(view, "[id='pipeline-flow-node-before/0'] .alternera-pill", "branch 1")
    end

    test "Preview shows the exchange the flow was opened with", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      exchange = record_run(tenant, pipeline)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
      render_hook(view, "select_node", %{"path" => "implementation/0"})

      assert has_element?(view, "#pipeline-flow-preview", "Linked exchange")
      assert has_element?(view, "#pipeline-flow-preview-pivot")

      # The Request end: that exchange's details, request first.
      render_hook(view, "select_node", %{"path" => "request"})
      assert has_element?(view, "#pipeline-flow-details h2", "Request")
      assert has_element?(view, "#pipeline-flow-exchange")

      assert has_element?(
               view,
               ~s(#pipeline-flow-details a[data-workbench-open="exchange:#{exchange.id}"])
             )

      render_hook(view, "select_node", %{"path" => "response"})
      assert has_element?(view, "#pipeline-flow-details h2", "Response")
    end

    test "Preview against offers the opened, linked and last-match exchanges", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      opened = record_run(tenant, pipeline)
      last = record_run(tenant, pipeline)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{opened.id}")

      bar = "#pipeline-flow-preview-bar"

      assert has_element?(
               view,
               "#{bar} #pipeline-flow-pipeline-preview-option-opened[aria-pressed='true']"
             )

      assert has_element?(
               view,
               "#{bar} #pipeline-flow-pipeline-preview-option-source[disabled]",
               "none"
             )

      assert has_element?(
               view,
               "#{bar} #pipeline-flow-pipeline-preview-option-last",
               "Last match"
             )

      # The last match: the newest run, the second one recorded.
      view |> element("#{bar} #pipeline-flow-pipeline-preview-option-last") |> render_click()
      render_hook(view, "select_node", %{"path" => "implementation/0"})

      assert has_element?(
               view,
               ~s(#pipeline-flow-preview a[data-workbench-open="exchange:#{last.id}"])
             )

      assert has_element?(
               view,
               "#{bar} #pipeline-flow-pipeline-preview-option-last[aria-pressed='true']"
             )
    end

    test "the refresh beside Last match moves the preview to a newer match", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      first = record_run(tenant, pipeline)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      bar = "#pipeline-flow-preview-bar"
      render_hook(view, "select_node", %{"path" => "implementation/0"})

      assert has_element?(
               view,
               ~s(#pipeline-flow-preview a[data-workbench-open="exchange:#{first.id}"])
             )

      newer = record_run(tenant, pipeline)
      view |> element("#{bar} #pipeline-flow-pipeline-preview-last-refresh") |> render_click()

      assert has_element?(
               view,
               ~s(#pipeline-flow-preview a[data-workbench-open="exchange:#{newer.id}"])
             )
    end

    test "the Request end without an exchange says how to get one", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      render_hook(view, "select_node", %{"path" => "request"})
      assert has_element?(view, "#pipeline-flow-preview-none", "No exchange to show")
    end

    # Configuration previews live: there is no Preview tab to switch to.
    test "the toolbar has Configuration, Tests and History, no Preview", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      render_hook(view, "select_node", %{"path" => "implementation/0"})

      assert has_element?(view, "#pipeline-flow-mode [phx-value-tab='configuration']")
      assert has_element?(view, "#pipeline-flow-mode [phx-value-tab='tests']")
      assert has_element?(view, "#pipeline-flow-mode [phx-value-tab='history']")
      refute has_element?(view, "#pipeline-flow-mode [phx-value-tab='preview']")
      refute has_element?(view, "#pipeline-flow-preview")
    end

    test "a dry run shows what a step that reaches outside used: its saved output", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      bot =
        create_proxy_user(tenant, %{
          display_name: "Lookup bot",
          auth_methods: [:password],
          auth_match: :any,
          pipelines_may_act_as: true
        })

      lookup = %{
        "id" => "lookup",
        "plugin" => "request",
        "on_error" => "continue",
        "settings" => %{
          "method" => "GET",
          "url" => "https://api.example.test/lookup",
          "target" => %{"in" => "vars", "name" => "result"},
          "proxy_user_id" => bot.id
        }
      }

      pipeline =
        create_pipeline(tenant, %{
          name: "Lookup #{System.unique_integer([:positive])}",
          before: [lookup]
        })

      call_exchange_id = Ecto.UUID.generate()

      pipeline
      |> Ash.Changeset.for_update(
        :save_step_output,
        %{
          step_id: "lookup",
          entry: %{
            "plugin" => "request",
            "fingerprint" => nil,
            "ran_at" => "2026-10-16T12:00:00.000000Z",
            "source" => "run",
            "exchange_id" => call_exchange_id,
            "summary" => %{"status" => 201},
            "writes" => [[%{"in" => "vars", "name" => "result"}, 201]],
            "writes_kept" => true,
            "record" => %{
              "request" => %{"method" => "GET", "url" => "https://api.example.test/lookup"},
              "response" => %{
                "status" => 201,
                "headers" => [["content-type", "application/json"]],
                "body" => %{"text" => ~s({"ok":true}), "size" => 11, "truncated" => false}
              }
            }
          }
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.update!(tenant: tenant.id, actor: user)

      record_run(tenant, pipeline)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      render_hook(view, "select_node", %{"path" => "before/0"})
      render_async(view)

      prefix = "#pipeline-flow-preview-"

      assert has_element?(view, "#{prefix}state-lookup[data-state]")
      refute has_element?(view, "#{prefix}state-lookup[data-state='dry']")
      assert has_element?(view, "#{prefix}pipeline-preview-step-output-lookup")
      assert has_element?(view, "#{prefix}pipeline-preview-output-lookup", "201")

      assert has_element?(
               view,
               "#{prefix}pipeline-preview-output-exchange-lookup[href='/search?exchange_id=#{call_exchange_id}']"
             )

      assert has_element?(view, "details#{prefix}pipeline-preview-output-copy-lookup")
    end

    test "a called pipeline previews what the caller's Call step ran of it", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline,
      callee: callee
    } do
      # A step of its own the dry run of the call runs (a Call skips the
      # callee's Upstream).
      callee
      |> Ash.Changeset.for_update(
        :update,
        %{
          before: [
            %{"id" => "tag", "plugin" => "fail", "settings" => %{}, "on_error" => "continue"}
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      # A POST: the caller's choice holds no branch, so After's Call runs.
      exchange = record_run(tenant, pipeline, "POST")

      # From the caller's flow, the Call step's link carries the exchange.
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
      render_hook(view, "select_node", %{"path" => "after/0"})

      assert has_element?(
               view,
               ~s(#pipeline-flow-details a[href="/pipelines/#{callee.id}/flow?exchange=#{exchange.id}"])
             )

      # In the caller's flow, the callee drawn in its Call step shows what
      # the dry run of that step ran of it.
      view |> element("#pipeline-flow-calls") |> render_click()

      assert has_element?(view, "[id='pipeline-flow-node-after/0'] .alternera-pill", "called")
      assert has_element?(view, "[id='pipeline-flow-node-c0:before/0'] .alternera-pill")

      # Its own flow dry-runs it on the same exchange.
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{callee}/flow?exchange=#{exchange.id}")
      render_hook(view, "select_node", %{"path" => "before/0"})

      assert has_element?(view, "#pipeline-flow-preview-steps")
      assert has_element?(view, "[id='pipeline-flow-node-before/0'] .alternera-pill")
    end

    test "a flow linked from another flow carries its exchange and opens on Configuration", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline,
      callee: callee
    } do
      exchange = record_run(tenant, pipeline, "POST")
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")

      render_hook(view, "select_node", %{"path" => "after/0"})
      link = "/pipelines/#{callee.id}/flow?exchange=#{exchange.id}"
      assert has_element?(view, ~s(#pipeline-flow-details a[href="#{link}"]))

      # An older link's `view=preview` opens on Configuration, which
      # previews on the exchange.
      {:ok, view, _html} = live(conn, link <> "&view=preview")

      assert has_element?(
               view,
               ~s(#pipeline-flow-mode [phx-value-tab='configuration'][aria-checked="true"])
             )
    end

    test "a flow linked from Executions opens on the other flow's Executions, same exchange", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline,
      callee: callee
    } do
      exchange = record_run(tenant, pipeline, "POST")

      {:ok, view, _html} =
        live(
          conn,
          ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}&pipeline_tab=executions"
        )

      render_hook(view, "select_node", %{"path" => "after/0"})

      link = "/pipelines/#{callee.id}/flow?exchange=#{exchange.id}&pipeline_tab=executions"
      assert has_element?(view, ~s(#pipeline-flow-details a[href="#{link}"]))
    end

    test "the called pipelines switch draws a callee inside its Call step", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline,
      callee: callee
    } do
      # The callee calls back: it is not drawn again inside itself.
      callee
      |> Ash.Changeset.for_update(
        :update,
        %{
          after: [
            %{"id" => "back", "plugin" => "call", "settings" => %{"pipeline_id" => pipeline.id}}
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      assert has_element?(view, "label", "Called pipelines (1)")
      refute has_element?(view, "#pipeline-flow-frame-c0")

      view |> element("#pipeline-flow-calls") |> render_click()

      assert has_element?(
               view,
               "[id='pipeline-flow-node-after/0'].alternera-flow-call #pipeline-flow-frame-c0",
               callee.name
             )

      assert has_element?(view, "[id='pipeline-flow-node-c0:implementation/0']")
      refute has_element?(view, "#pipeline-flow-frame-c1")

      render_hook(view, "select_node", %{"path" => "c0:implementation/0"})
      assert has_element?(view, "#pipeline-flow-details", "in #{callee.name}")

      view |> element("#pipeline-flow-calls") |> render_click()
      refute has_element?(view, "#pipeline-flow-frame-c0")
      refute has_element?(view, "#pipeline-flow-details")
    end

    test "a Call step opens and closes its callee on its own", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline,
      callee: callee
    } do
      # The callee calls a third pipeline: drawn inside it, as c1.
      inner = create_pipeline(tenant, %{name: "Ledger #{System.unique_integer([:positive])}"})

      callee
      |> Ash.Changeset.for_update(
        :update,
        %{
          after: [
            %{"id" => "ledger", "plugin" => "call", "settings" => %{"pipeline_id" => inner.id}}
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      assert has_element?(view, "label", "Called pipelines (2)")

      # One Call step opens alone: the switch stays off, the inner Call
      # step offers its own toggle.
      view |> element("[id='pipeline-flow-call-toggle-after/0']") |> render_click()
      assert has_element?(view, "[id='pipeline-flow-node-after/0'] #pipeline-flow-frame-c0")
      refute has_element?(view, "#pipeline-flow-frame-c1")
      assert has_element?(view, ~s(#pipeline-flow-calls[aria-checked="false"]))

      view |> element("[id='pipeline-flow-call-toggle-c0:after/0']") |> render_click()
      assert has_element?(view, "#pipeline-flow-frame-c1", inner.name)
      assert has_element?(view, ~s(#pipeline-flow-calls[aria-checked="true"]))

      # Closing the outer one hides both, and the details of a step of
      # the inner callee.
      render_hook(view, "select_node", %{"path" => "c1:implementation/0"})
      assert has_element?(view, "#pipeline-flow-details", "in #{inner.name}")

      view |> element("[id='pipeline-flow-call-toggle-after/0']") |> render_click()
      refute has_element?(view, "#pipeline-flow-frame-c0")
      refute has_element?(view, "#pipeline-flow-frame-c1")
      refute has_element?(view, "#pipeline-flow-details")
      assert has_element?(view, ~s(#pipeline-flow-calls[aria-checked="false"]))

      # Not all open: the switch opens every one, and its next click
      # closes every one.
      view |> element("#pipeline-flow-calls") |> render_click()
      assert has_element?(view, "#pipeline-flow-frame-c0")
      assert has_element?(view, "#pipeline-flow-frame-c1")

      view |> element("#pipeline-flow-calls") |> render_click()
      refute has_element?(view, "#pipeline-flow-frame-c0")
    end

    test "the Calls box shows a called pipeline in its step; Hide takes it off", %{
      conn: conn,
      pipeline: pipeline,
      callee: callee
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      assert has_element?(view, "#pipeline-flow-calls-box", callee.name)

      show =
        view
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("button[id^='pipeline-flow-calls-box-'][id$='-show']")
        |> LazyHTML.attribute("id")

      assert [show] = show
      view |> element("##{show}") |> render_click()

      assert has_element?(view, "[id='pipeline-flow-node-after/0'] #pipeline-flow-frame-c0")
      # Every call is drawn: nothing left to show.
      refute has_element?(view, "#pipeline-flow-calls-box")

      hide = "[id='pipeline-flow-call-toggle-after/0']"
      assert view |> element(hide) |> render() =~ "Hide"
      view |> element(hide) |> render_click()

      refute has_element?(view, "#pipeline-flow-frame-c0")
      assert has_element?(view, "#pipeline-flow-calls-box", callee.name)
    end

    test "a Call step's Preview shows the inputs it gave its callee", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline,
      callee: callee
    } do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{
          after: [
            %{
              "id" => "audit",
              "plugin" => "call",
              "settings" => %{
                "pipeline_id" => callee.id,
                "inputs" => [%{"name" => "item", "value" => "forty-two"}]
              }
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      # A POST: After's Call runs.
      exchange = record_run(tenant, pipeline, "POST")
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")

      render_hook(view, "select_node", %{"path" => "after/0"})

      assert has_element?(
               view,
               ~s(#pipeline-flow-details [data-input="input.item"]),
               "forty-two"
             )
    end

    test "a save of the pipeline redraws it", %{conn: conn, pipeline: pipeline, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      refute has_element?(view, "[id='pipeline-flow-node-on_error/0']")

      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{on_error: [%{"id" => "answer", "plugin" => "fail", "settings" => %{}}]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      meta = %Meta{action: :updated, via: :system, at: DateTime.utc_now()}
      send(view.pid, {:pipeline_changed, tenant.id, pipeline.id, meta})
      assert has_element?(view, "[id='pipeline-flow-node-on_error/0']", "answer")
    end

    # No draft session open (none was started, or it closed after the page
    # drew the flow): a save made elsewhere is told. A nil draft once
    # raised in the check for unsaved changes and took the page down.
    test "a save made elsewhere with no draft open is told", %{
      pipeline: pipeline,
      tenant: tenant,
      user: user
    } do
      state = FlowState.build(pipeline, user)
      assert state.draft == nil

      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{on_error: [%{"id" => "answer", "plugin" => "fail", "settings" => %{}}]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      meta = %Meta{action: :updated, via: :assistant, at: DateTime.utc_now()}
      fresh = FlowState.follow_saved(state, pipeline.id, meta, user)

      assert fresh.edit_notice ==
               {:info, "The assistant saved this pipeline: this is the saved version."}
    end

    test "an unknown pipeline goes back to the list", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/pipelines"}}} =
               live(conn, ~p"/pipelines/#{Ash.UUID.generate()}/flow")
    end

    # The render before the socket connects builds no flow: it reads only
    # whether the page may be shown and what it is called.
    test "before the socket connects: the heading and a loading line", %{
      conn: conn,
      pipeline: pipeline
    } do
      html = conn |> get(~p"/pipelines/#{pipeline}/flow") |> html_response(200)
      document = LazyHTML.from_document(html)

      assert document |> LazyHTML.query("title") |> LazyHTML.text() =~ "Flow: #{pipeline.name}"
      assert document |> LazyHTML.query("h1") |> LazyHTML.text() =~ pipeline.name
      assert document |> LazyHTML.query("#pipeline-flow-loading") |> Enum.count() == 1
      assert document |> LazyHTML.query("[id='pipeline-flow-node-before/0']") |> Enum.empty?()
    end

    test "an unknown pipeline is refused before the socket connects", %{conn: conn} do
      conn = get(conn, ~p"/pipelines/#{Ash.UUID.generate()}/flow")

      assert redirected_to(conn) == "/pipelines"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Pipeline not found"
    end
  end

  describe "at a revision" do
    # The pipeline saved once more: revision 2 has an On error step that
    # revision 1, the one created, does not.
    defp save_on_error(pipeline, tenant) do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{on_error: [%{"id" => "answer", "plugin" => "fail", "settings" => %{}}]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)
    end

    test "draws the pipeline as it was, read only, and links to the current one", %{
      conn: conn,
      pipeline: pipeline,
      tenant: tenant
    } do
      %{revision: 2} = save_on_error(pipeline, tenant)

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?revision=1")

      refute has_element?(view, "[id='pipeline-flow-node-on_error/0']")
      assert has_element?(view, "#pipeline-flow-revision", "revision 1")
      assert has_element?(view, "#pipeline-flow-revision", "revision 2 now")

      assert has_element?(
               view,
               ~s(#pipeline-flow-revision-current[href="/pipelines/#{pipeline.id}/flow"])
             )

      # Nothing is edited at an earlier revision: no bottom bar.
      refute has_element?(view, "#pipeline-flow-edit")
      refute has_element?(view, "#pipeline-flow-actions")
    end

    test "at the current revision is the pipeline as it is", %{
      conn: conn,
      pipeline: pipeline,
      tenant: tenant
    } do
      save_on_error(pipeline, tenant)

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?revision=2")

      assert has_element?(view, "[id='pipeline-flow-node-on_error/0']", "answer")
      refute has_element?(view, "#pipeline-flow-revision")
    end

    test "a deleted pipeline is drawn from its versions", %{
      conn: conn,
      pipeline: pipeline,
      tenant: tenant
    } do
      pipeline
      |> Ash.Changeset.for_destroy(:destroy, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.destroy!(tenant: tenant.id)

      {:ok, view, _html} =
        live(conn, "/pipelines/#{pipeline.id}/flow?revision=1&tenant_id=#{tenant.id}")

      assert has_element?(view, "[id='pipeline-flow-node-before/0']")
      assert has_element?(view, "#pipeline-flow-revision", "revision 1")
      refute has_element?(view, "#pipeline-flow-revision-current")
      refute has_element?(view, "#pipeline-flow-open-editor")
    end

    test "a deleted pipeline's revision no version holds is refused before the socket connects",
         %{conn: conn, pipeline: pipeline, tenant: tenant} do
      pipeline
      |> Ash.Changeset.for_destroy(:destroy, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.destroy!(tenant: tenant.id)

      path = "/pipelines/#{pipeline.id}/flow?tenant_id=#{tenant.id}&revision="
      kept = conn |> get(path <> "1") |> html_response(200) |> LazyHTML.from_document()

      assert kept |> LazyHTML.query("h1") |> LazyHTML.text() =~ pipeline.name

      conn = get(conn, path <> "9")

      assert redirected_to(conn) == "/pipelines"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Pipeline not found"
    end

    test "a revision no version holds draws the pipeline as it is, and says so", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?revision=9")

      assert has_element?(view, "#pipeline-flow-revision", "not kept")
      assert has_element?(view, "[id='pipeline-flow-node-before/0']")
    end
  end

  describe "the Workbench tab" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)
      :ok
    end

    defp mount_workbench(conn) do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/pipelines",
        "stored" => nil
      })

      view
    end

    # The flow edits, and its canvas needs the height: its frame sits at the
    # top of the window, not where a viewer's lone tab was centred.
    test "a flow's tab pins the frame at the top", %{conn: conn, pipeline: pipeline} do
      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})

      assert has_element?(view, "#workbench[data-pinned='true']")
      assert has_element?(view, "#workbench[data-pin-at-top='true']")
    end

    test "one tab per pipeline: a link with another exchange switches its Preview", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      first = record_run(tenant, pipeline)
      second = record_run(tenant, pipeline)
      key = "pipeline-flow:#{pipeline.id}"
      canvas = "#" <> Workbench.item_dom_id(key) <> "-flow"

      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => "#{key}?exchange=#{first.id}"})
      assert has_element?(view, "#workbench-tab-0-select")

      view |> element(canvas) |> render_hook("select_node", %{"path" => "implementation/0"})

      assert has_element?(
               view,
               ~s(#{canvas}-preview a[data-workbench-open="exchange:#{first.id}"])
             )

      render_hook(view, "open", %{"item" => "#{key}?exchange=#{second.id}"})
      refute has_element?(view, "#workbench-tab-1-select")

      assert has_element?(
               view,
               ~s(#{canvas}-preview a[data-workbench-open="exchange:#{second.id}"])
             )
    end

    test "an older key's view=preview opens the tab on Configuration, on its exchange", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      exchange = record_run(tenant, pipeline)
      key = "pipeline-flow:#{pipeline.id}"
      mode = "#" <> Workbench.item_dom_id(key) <> "-flow-mode"
      canvas = "#" <> Workbench.item_dom_id(key) <> "-flow"

      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => "#{key}?exchange=#{exchange.id}&view=preview"})
      assert has_element?(view, ~s(#{mode} [phx-value-tab='configuration'][aria-checked="true"]))

      # Asked for again with another exchange: the same tab previews on it.
      second = record_run(tenant, pipeline)
      view |> element(canvas) |> render_hook("select_node", %{"path" => "implementation/0"})
      render_hook(view, "open", %{"item" => "#{key}?exchange=#{second.id}&view=preview"})
      refute has_element?(view, "#workbench-tab-1-select")

      assert has_element?(
               view,
               ~s(#{canvas}-preview a[data-workbench-open="exchange:#{second.id}"])
             )
    end

    test "an earlier revision opens in a tab of its own", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{on_error: [%{"id" => "answer", "plugin" => "fail", "settings" => %{}}]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})
      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}?revision=1"})

      assert has_element?(view, "#workbench-tab-0-select", "Flow · #{pipeline.name}")
      assert has_element?(view, "#workbench-tab-1-select", "(revision 1)")

      key = "pipeline-flow:#{pipeline.id}?revision=1"
      dom = Workbench.item_dom_id(key)
      assert has_element?(view, "##{dom}-revision", "revision 1")
      refute has_element?(view, "[id='#{dom}-flow-node-on_error/0']")
    end

    test "opens as a tab, and keeps a pick and the wrappers across a switch", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline,
      callee: callee
    } do
      wrapper = create_wrapper(tenant)
      key = "pipeline-flow:#{pipeline.id}"
      canvas = "#" <> Workbench.item_dom_id(key) <> "-flow"

      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => key})

      assert has_element?(view, "#workbench-tab-0-select", "Flow · #{pipeline.name}")
      assert has_element?(view, "[id='#{String.trim_leading(canvas, "#")}-node-before/0']")
      # Save is in the tab's footer; Open in editor and Open as page are gone.
      assert has_element?(view, "#workbench-modal-actions #{canvas}-edit-save", "Save")
      refute has_element?(view, "#workbench-pipeline-flow-edit")
      refute has_element?(view, "#workbench-pipeline-flow-page")

      view |> element(canvas) |> render_hook("select_node", %{"path" => "before/0"})
      view |> element("#{canvas}-wrappers") |> render_click()
      assert has_element?(view, "#{canvas}-details", "Choice")
      assert has_element?(view, "#{canvas}-frame-w0", wrapper.name)

      # A save made meanwhile (in the editor's tab) is there when the tab
      # is shown again.
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{on_error: [%{"id" => "answer", "plugin" => "fail", "settings" => %{}}]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      # Another tab and back: the tab is drawn again from its state.
      render_hook(view, "open", %{"item" => "pipeline-flow:#{callee.id}"})
      assert has_element?(view, "#workbench-tab-1-select", "Flow · #{callee.name}")
      view |> element("#workbench-tab-0-select") |> render_click()

      assert has_element?(view, "#{canvas}-details", "Choice")
      assert has_element?(view, "#{canvas}-frame-w0", wrapper.name)

      assert has_element?(
               view,
               "[id='#{String.trim_leading(canvas, "#")}-node-on_error/0']",
               "answer"
             )
    end
  end
end
