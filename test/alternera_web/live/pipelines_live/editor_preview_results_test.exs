defmodule AlterneraWeb.PipelinesLive.EditorPreviewResultsTest do
  @moduledoc """
  The pipeline editor's preview panel, continued from
  `AlterneraWeb.PipelinesLive.EditorPreviewTest`: a saved pipeline and its
  exchange (stored with it, gone, or never had), the body transformations
  before and after, what a log viewer sees masked, and the tree of a
  choice, a caught error and a Respond step. The two files run side by
  side and share `AlterneraWeb.EditorPreviewHelpers`.

  What follows the tenant's settings (the body-transformation gate, on and
  off, the masking a log viewer sees) the LiveView reads from this test's
  own settings cache instance: the tenant is created with the gate off, and
  a test that wants it on turns it on with `update_tenant_and_sync/2` last.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog
  import AlterneraWeb.EditorPreviewHelpers

  alias Alternera.DataMasker
  alias Alternera.Pipelines.Pipeline

  setup :setup_editor_preview

  describe "a tenant admin" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "tenant_admin")}
    end

    test "saving the seeded pipeline stores the exchange it came from", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx.exchange.id))

      view |> form("#pipeline-editor-form") |> render_submit()

      assert [pipeline] = Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false)
      assert_redirect(view, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert pipeline.source_exchange_id == ctx.exchange.id
    end

    test "an existing pipeline shows its directives and response", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          steps: [
            %{
              "plugin" => "rewrite",
              "settings" => %{
                "direction" => "response",
                "rewrites" => [%{"type" => "headers", "remove" => ["server"]}]
              }
            },
            %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}
          ]
        })

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-editor-with-preview")
      assert has_element?(view, "#pipeline-preview-directives", "timeout_ms")
      assert has_element?(view, "#pipeline-preview-directives", "30000")

      assert has_element?(
               view,
               "#pipeline-preview-response-headers [data-header='server'][data-status='removed']"
             )
    end

    test "a pipeline whose exchange is no longer stored says so", ctx do
      pipeline = insert_pipeline(ctx.tenant, %{source_exchange_id: Ecto.UUID.generate()})

      {view, log} =
        with_log(fn ->
          {:ok, view, _html} =
            live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

          view
        end)

      assert has_element?(view, "#pipeline-preview-gone")
      refute has_element?(view, "#pipeline-preview-result")
      assert log =~ "is no longer stored"
    end

    test "a pipeline not made from an exchange has no preview", ctx do
      pipeline = insert_pipeline(ctx.tenant, %{})

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-editor")
      refute has_element?(view, "#pipeline-preview")
      refute has_element?(view, "#pipeline-preview-run")
      assert has_element?(view, "#pipeline-editor-with-preview #pipeline-preview-empty")

      # Nor JSON path completions: there is no body to read them from. The
      # stored Rewrite step is step 0; a Transform step goes after it.
      add_step(view, "transform")
      add_transformation(view, 1, "request", "json_remove")

      assert has_element?(view, "#pipeline-step-before-1-request-0-field")
      refute has_element?(view, "#pipeline-step-before-1-request-0-field[data-suggestions]")
    end

    test "a blank new pipeline has no preview, only the empty Preview column", ctx do
      {:ok, view, _html} = live(ctx.conn, "/pipelines/new/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-editor")
      refute has_element?(view, "#pipeline-preview")

      assert has_element?(
               view,
               "#pipeline-editor-with-preview #pipeline-preview-empty",
               "Link an exchange in Details to preview the pipeline against it."
             )
    end

    test "a body transformation shows the body before and after", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          steps: [
            %{
              "plugin" => "transform",
              "settings" => %{
                "direction" => "request",
                "actions" => [%{"action" => "append", "value" => "<!>"}]
              }
            }
          ]
        })

      # The settings cache entry is what the preview reads; write it last.
      update_tenant_and_sync(ctx.tenant, %{body_transformations_enabled: true})

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-preview-body-request[data-changed='true']")

      # The staleness review's diff: the line before removed, the line after
      # added, escaped as text, not markup.
      assert has_element?(view, "#pipeline-preview-body-request-diff", ~s(- {"qty":1}))
      assert has_element?(view, "#pipeline-preview-body-request-diff", ~s(+ {"qty":1}<!>))
      refute has_element?(view, "#pipeline-preview-body-request-unchanged")

      # The full bodies sit behind the toggle, hidden until it is pressed.
      assert has_element?(view, "#pipeline-preview-body-request-toggle")
      assert has_element?(view, "#pipeline-preview-body-request-full.hidden")

      # Through the body viewer: JSON pretty-printed (the text filter
      # collapses the indentation) and coloured by its hook; a body that no
      # longer parses as JSON is shown as it is.
      assert has_element?(
               view,
               "#pipeline-preview-body-request-full pre#pipeline-preview-body-request-before" <>
                 "[phx-hook='BodyDisplay'][data-is-json='true'][data-is-prettified='true']",
               ~s({ "qty": 1 })
             )

      assert has_element?(view, "#pipeline-preview-body-request-before-container", "Before")

      assert has_element?(
               view,
               "#pipeline-preview-body-request-full pre#pipeline-preview-body-request-after" <>
                 "[phx-hook='BodyDisplay'][data-is-prettified='false']",
               ~s({"qty":1}<!>)
             )

      assert has_element?(view, "#pipeline-preview-body-request-after-container", "After")
      # No Prettify / Raw buttons: they re-read a stored body.
      refute has_element?(view, "#pipeline-preview-body-request-full [phx-click='prettify_body']")
      refute has_element?(view, "#pipeline-preview-body-request-full [phx-click='show_raw_body']")

      # No response body step: the response body goes through unchanged.
      assert has_element?(view, "#pipeline-preview-body-response-toggle", "Show body")
      refute has_element?(view, "#pipeline-preview-body-response-diff")
    end

    test "a body step's row carries the card's streams / holds the body cue", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          steps: [
            %{
              "plugin" => "transform",
              "settings" => %{
                "direction" => "request",
                "actions" => [%{"action" => "append", "value" => "<!>"}]
              }
            },
            %{
              "plugin" => "transform",
              "settings" => %{
                "direction" => "request",
                "actions" => [
                  %{"action" => "regex_replace", "pattern" => "q", "replacement" => "Q"}
                ]
              }
            }
          ]
        })

      update_tenant_and_sync(ctx.tenant, %{body_transformations_enabled: true})

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      # The preview runs the held path: the streaming step's cue says so.
      assert has_element?(
               view,
               "#pipeline-preview-body-request-steps-1-streams" <>
                 "[title='Streams on live traffic; the preview holds the body']",
               "streams"
             )

      assert has_element?(
               view,
               "#pipeline-preview-body-request-steps-2-holds[title*='regex_replace needs the whole body']"
             )
    end

    test "a JSON body is diffed pretty-printed, by its content type", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          steps: [
            %{
              "plugin" => "transform",
              "settings" => %{
                "direction" => "response",
                "actions" => [
                  %{"action" => "json_set", "field" => "ok", "value" => "false"}
                ]
              }
            }
          ]
        })

      update_tenant_and_sync(ctx.tenant, %{body_transformations_enabled: true})

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      # The text filter collapses whitespace: `-   "ok": true` reads `- "ok": true`.
      assert has_element?(view, "#pipeline-preview-body-response-diff", ~s(- "ok": true))
      assert has_element?(view, "#pipeline-preview-body-response-diff", ~s(+ "ok": false))
    end

    test "a collapsed section sums up its changes and step outcomes; a body sits inside its side",
         ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          steps: [
            %{
              "id" => "append-1",
              "plugin" => "transform",
              "settings" => %{
                "direction" => "response",
                "actions" => [%{"action" => "append", "value" => "!"}]
              }
            },
            %{
              "id" => "script-1",
              "plugin" => "script",
              # Continue past the failure: under the default policy the
              # exchange fails closed and the preview shows the 502 instead.
              "on_error" => "continue",
              "settings" => %{
                "direction" => "response",
                "language" => "lua",
                "source" => "return 42\n"
              }
            }
          ]
        })

      update_tenant_and_sync(ctx.tenant, %{body_transformations_enabled: true})

      # A script that returns a number fails its step, which is logged.
      {{:ok, view, _html}, _log} =
        with_log(fn ->
          live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
        end)

      # Shown by CSS only while the section's toggle reads collapsed.
      summary = "#pipeline-preview-response-section-summary.hidden"

      assert has_element?(
               view,
               summary <> " #pipeline-preview-response-section-changes",
               "body changed"
             )

      # The Upstream pivot counts as an applied step of the response side,
      # with the append.
      assert has_element?(
               view,
               summary <> " [data-outcome-count='applied']",
               "2 applied"
             )

      assert has_element?(view, summary <> " [data-outcome-count='failed']", "1 failed")
      refute has_element?(view, summary <> " [data-outcome-count='skipped']")

      # The body, its diff and its steps' outcomes are inside the Response
      # section's content, in a collapsible section of their own.
      content = "#pipeline-preview-response-section-content "
      assert has_element?(view, content <> "#pipeline-preview-body-response-section-content")
      assert has_element?(view, content <> "#pipeline-preview-body-response-diff")
      assert has_element?(view, content <> "#pipeline-preview-body-response-toggle")

      assert has_element?(
               view,
               content <> "#pipeline-preview-body-response-steps [data-step-outcome='failed']"
             )

      assert has_element?(
               view,
               "#pipeline-preview-body-response-section-toggle[data-remember='pipelinePreview.response_body']"
             )

      assert has_element?(view, "#pipeline-preview-body-response-section-status", "changed")

      assert has_element?(
               view,
               "#pipeline-preview-body-response-section-counts [data-outcome-count='failed']"
             )

      # No request body steps: the request body goes through, with no counts.
      assert has_element?(view, "#pipeline-preview-body-request-section-status", "no body step")

      refute has_element?(
               view,
               "#pipeline-preview-body-request-section-counts [data-outcome-count]"
             )

      refute has_element?(view, "#pipeline-preview-request-section-counts")
    end

    test "a body transformation that leaves the body as it was says it is unchanged", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          steps: [
            %{
              "plugin" => "transform",
              "settings" => %{
                "direction" => "response",
                "actions" => [
                  %{"action" => "replace", "value" => ~s({"ok":true})}
                ]
              }
            }
          ]
        })

      update_tenant_and_sync(ctx.tenant, %{body_transformations_enabled: true})

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-preview-body-response[data-changed='false']")
      assert has_element?(view, "#pipeline-preview-body-response-unchanged", "Unchanged")
      refute has_element?(view, "#pipeline-preview-body-response-diff")

      assert has_element?(
               view,
               "#pipeline-preview-body-response-full " <>
                 "#pipeline-preview-body-response-after[data-is-prettified='true']",
               ~s({ "ok": true })
             )
    end

    test "a body transformation with the tenant gate off says why it is skipped", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          steps: [
            %{
              "plugin" => "transform",
              "settings" => %{
                "direction" => "response",
                "actions" => [%{"action" => "append", "value" => "!"}]
              }
            }
          ]
        })

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-preview-body-response", "body transformations are off")
      refute has_element?(view, "#pipeline-preview-body-response-before")

      # The failed step links to the setting that turns them on.
      assert has_element?(
               view,
               ~s(#pipeline-preview-body-response a[href="/tenants/#{ctx.tenant.id}?tenants_tab=settings"]),
               "Turn on body transformations"
             )
    end
  end

  describe "a log_viewer" do
    setup %{conn: conn, tenant: tenant, exchange: exchange} do
      pipeline = insert_pipeline(tenant, %{source_exchange_id: exchange.id})
      {:ok, conn: sign_in(conn, tenant, "log_viewer"), pipeline: pipeline}
    end

    test "sees and refreshes the preview of a pipeline it may only read", ctx do
      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-editor-read-only-note")
      assert has_element?(view, "#pipeline-preview-match[data-matched='true']")

      run_preview(view)

      assert has_element?(view, "#pipeline-preview-match[data-matched='true']")

      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='X-Env'][data-status='added']",
               "staging"
             )
    end

    test "sees the recorded values masked", ctx do
      masked =
        DataMasker.mask_headers(ctx.exchange.request_headers, ctx.tenant.id)["authorization"]

      # The tenant's default masking covers authorization.
      refute masked == "Bearer very-secret-token"

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='authorization']",
               masked
             )

      refute render(element(view, "#pipeline-preview")) =~ "very-secret-token"
    end

    test "sees a recorded header value masked as a value's placeholder", ctx do
      masked =
        DataMasker.mask_headers(ctx.exchange.request_headers, ctx.tenant.id)["authorization"]

      refute masked == "Bearer very-secret-token"

      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          steps: [
            %{
              "plugin" => "rewrite",
              "settings" => %{
                "direction" => "request",
                "rewrites" => [
                  %{"type" => "headers", "modify" => %{"Authorization" => ""}}
                ]
              }
            }
          ]
        })

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-modify-0-value[placeholder='#{masked}']"
             )

      refute render(element(view, "#pipeline-steps")) =~ "very-secret-token"
    end
  end

  describe "the tree" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "tenant_admin")}
    end

    defp header_step(id, name, value) do
      %{
        "id" => id,
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{name => value}}]}
      }
    end

    test "shows the branch a choice took, and only that branch's step ran", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          on_receive: [
            %{
              "id" => "by-method",
              "type" => "choice",
              "branches" => [
                %{
                  "when" => [%{"type" => "method", "value" => "GET"}],
                  "steps" => [header_step("get-branch", "X-Branch", "get")]
                },
                %{
                  "when" => [%{"type" => "method", "value" => "POST"}],
                  "steps" => [header_step("post-branch", "X-Branch", "post")]
                }
              ],
              "otherwise" => [header_step("other-branch", "X-Branch", "other")]
            }
          ]
        })

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      steps = "#pipeline-preview-request-steps"
      assert has_element?(view, "#{steps} [data-step-outcome='branched']", "Choice")
      assert has_element?(view, "#{steps} [data-step-outcome='branched']", "branch 2")
      assert has_element?(view, "#{steps} [data-step-id]", "post-branch")
      refute has_element?(view, "#{steps} [data-step-id]", "get-branch")
      # The branch's step sits one level in.
      assert has_element?(view, "#{steps} [data-depth='1'][data-step-outcome='applied']")

      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='X-Branch']",
               "post"
             )

      refute has_element?(view, "#pipeline-preview-request-stop")
    end

    test "shows a caught error: the failed step, the catch that caught it, its steps", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          on_receive: [
            %{
              "id" => "guard",
              "type" => "try",
              "steps" => [
                %{
                  "id" => "boom",
                  "plugin" => "fail",
                  "settings" => %{"type" => "boom", "message" => "on purpose"}
                }
              ],
              "catches" => [
                %{
                  "errors" => ["boom"],
                  "steps" => [header_step("handled", "X-Caught", "yes")],
                  "then" => "continue"
                }
              ]
            }
          ]
        })

      {{:ok, view, _html}, _log} =
        with_log(fn ->
          live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
        end)

      steps = "#pipeline-preview-request-steps"
      assert has_element?(view, "#{steps} [data-step-outcome='caught']", "catch 1 caught boom")
      assert has_element?(view, "#{steps} [data-step-outcome='failed']", "boom")
      assert has_element?(view, "#{steps} [data-step-id]", "handled")

      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='X-Caught']",
               "yes"
             )

      # Caught and continued: the steps did not stop.
      refute has_element?(view, "#pipeline-preview-request-stop")
    end

    test "shows a Respond step's answer on the request, by step; its body in the response", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          on_receive: [
            %{
              "id" => "teapot",
              "plugin" => "respond",
              "settings" => %{
                "status" => 418,
                "body" => "short and stout",
                "content_type" => "text/plain"
              }
            }
          ]
        })

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      stop = "#pipeline-preview-request-stop[data-stop='respond']"
      # A Respond on the request side before the sections answers early.
      assert has_element?(view, stop, "Answered early by step teapot: status 418")
      assert has_element?(view, stop, "The request goes no further")
      assert has_element?(view, stop, "text/plain")
      assert has_element?(view, stop, "15 bytes")
      refute render(element(view, stop)) =~ "short and stout"

      assert has_element?(
               view,
               "#pipeline-preview-body-response-section-status",
               "answer"
             )

      assert render(element(view, "#pipeline-preview-body-response")) =~ "short and stout"
      # Shown open, not as "Unchanged" behind the full-bodies toggle.
      assert has_element?(view, "#pipeline-preview-body-response-answer-container")
      refute has_element?(view, "#pipeline-preview-body-response-unchanged")
      refute has_element?(view, "#pipeline-preview-body-response-toggle")

      assert has_element?(
               view,
               "#pipeline-preview-request-steps [data-step-outcome='responded']",
               "teapot"
             )
    end

    test "shows an error no try caught as the end of the phase", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          on_receive: [
            %{
              "id" => "deny",
              "plugin" => "fail",
              "settings" => %{"type" => "denied", "message" => "no entry", "status" => 403}
            }
          ]
        })

      {{:ok, view, _html}, _log} =
        with_log(fn ->
          live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
        end)

      assert has_element?(
               view,
               "#pipeline-preview-request-stop[data-stop='error']",
               "denied: no entry (step deny)"
             )
    end

    test "shows a response step's answer as the response the client gets", ctx do
      pipeline =
        insert_pipeline(ctx.tenant, %{
          source_exchange_id: ctx.exchange.id,
          # The body is not held for the tenant here: Bypass skips the
          # Transform, so the Fail after it is what fails.
          over_limit: "bypass",
          on_send: [
            %{
              "id" => "grow",
              "plugin" => "transform",
              "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
            },
            %{
              "id" => "deny",
              "plugin" => "fail",
              "settings" => %{"type" => "denied", "message" => "no entry", "status" => 403}
            }
          ],
          on_error: [
            %{
              "id" => "sorry",
              "plugin" => "respond",
              "settings" => %{
                "status" => 504,
                "body" => ~s({"error":"test"}),
                "content_type" => "application/json"
              }
            }
          ]
        })

      {{:ok, view, _html}, _log} =
        with_log(fn ->
          live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
        end)

      stop = "#pipeline-preview-response-stop[data-stop='respond']"
      assert has_element?(view, stop, "Answered on the response by step sorry: status 504")
      assert has_element?(view, stop, "The answer replaces the upstream's response.")

      # The head after the steps is the answer's, the upstream's struck through.
      status = "#pipeline-preview-response-status[data-changed='true']"
      assert has_element?(view, status, "201")
      assert has_element?(view, status, "504")

      # The body is the answer's, whole and open, with the steps that ran
      # before it.
      assert has_element?(view, "#pipeline-preview-body-response-section-status", "answer")
      assert has_element?(view, "#pipeline-preview-body-response-answer-container")
      assert render(element(view, "#pipeline-preview-body-response")) =~ "test"
      refute has_element?(view, "#pipeline-preview-body-response-unchanged")

      steps = "#pipeline-preview-body-response-steps"
      assert has_element?(view, "#{steps} [data-step-outcome='failed']", "deny")
      assert has_element?(view, "#{steps} [data-step-outcome='responded']", "sorry")
    end
  end
end
