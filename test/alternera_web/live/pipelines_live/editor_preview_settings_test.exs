defmodule AlterneraWeb.PipelinesLive.EditorPreviewSettingsTest do
  @moduledoc """
  The pipeline editor's preview panel where it follows the tenant's
  settings: the body-transformation gate, on and off, and the masking a
  member who may only read the pipeline sees. The rest of the preview is
  in `AlterneraWeb.PipelinesLive.EditorPreviewTest`.
  """

  # async: false — the preview reads the tenant's body-transformation gate
  # and masking from the application-wide `SettingsCache`: the LiveView
  # does not inherit an async test's isolated instance, so those settings
  # reach it only through the global cache.
  use AlterneraWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Alternera.DataMasker
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange

  setup do
    tenant =
      create_tenant(%{
        name: "T#{System.unique_integer([:positive])}",
        body_transformations_enabled: false
      })

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://preview.example.test/orders/7",
        status_code: 201,
        request_headers: %{
          "content-type" => "application/json",
          "authorization" => "Bearer very-secret-token"
        },
        response_headers: %{"content-type" => "application/json", "server" => "nginx"},
        request_text_body: ~s({"qty":1}),
        request_content_type: "application/json",
        response_text_body: ~s({"ok":true}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, exchange: exchange}
  end

  defp sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  defp insert_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Preview #{System.unique_integer([:positive])}",
          host_pattern: "preview.example.test",
          priority: 100,
          enabled: true,
          conditions: [
            %{"type" => "method", "value" => "POST"},
            %{"type" => "path", "pattern" => "/orders/7", "operator" => "equals"}
          ],
          steps: [
            %{
              "plugin" => "rewrite",
              "settings" => %{
                "direction" => "request",
                "rewrites" => [%{"type" => "headers", "add" => %{"X-Env" => "staging"}}]
              }
            }
          ]
        },
        attrs
      )
      |> Alternera.PipelineFactory.with_steps(),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  describe "a tenant admin" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "tenant_admin")}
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
end
