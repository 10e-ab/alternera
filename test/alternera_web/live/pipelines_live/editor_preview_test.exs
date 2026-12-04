defmodule AlterneraWeb.PipelinesLive.EditorPreviewTest do
  @moduledoc """
  The pipeline editor's preview panel, shown for a pipeline made from a
  recorded exchange (`source_exchange_id`), beside the form: the preview
  runs the pipeline as the editor holds it, unsaved edits included, against
  that exchange when the editor opens and after every change, and shows the
  match, the request and response before and after, and the bodies, masked
  for the viewer. The exchange is read once per editor session; Refresh
  reads it again. It sends and writes nothing, so a member who may only
  read the pipeline sees it too.

  What follows the tenant's settings (the body-transformation gate, the
  masking a log viewer sees) is in
  `AlterneraWeb.PipelinesLive.EditorPreviewSettingsTest`, which stays
  serial: the LiveView reads those from the application-wide settings
  cache, not this async test's own instance.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange

  setup do
    for module <- [AlterneraWeb.PipelinesLive.PreviewPanel, Alternera.Pipelines.Preview] do
      Alternera.LogLevelHelpers.raise_module_level(module, :info)
    end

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

  defp new_path(exchange_id),
    do:
      "/pipelines/new/flow?pipeline_layout=parallel&" <>
        URI.encode_query(from_exchange: exchange_id)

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

  defp run_preview(view), do: view |> element("#pipeline-preview-run") |> render_click()

  # A step editor's text field as the browser reports it while it is typed:
  # its own change event, `_target` naming it, no blur.
  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  # Opens the editor on the exchange's seed and adds the request step of
  # `plugin` (Rewrite unless named) the tests work in as step 0 (the seed
  # itself has no steps).
  defp open_with_request_step(conn, exchange_id, plugin \\ "rewrite") do
    {:ok, view, html} = live(conn, new_path(exchange_id))
    add_step(view, plugin)
    {:ok, view, html}
  end

  # Adds a step of `plugin` from a section's picker: Before's (request
  # side), or for `side` "response" After's.
  defp add_step(view, plugin, _index \\ nil, side \\ "request") do
    list = if side == "response", do: "after", else: "before"

    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})

    view
  end

  # The card of the step at `index` of its side's section.
  defp card(index, "request"), do: "pipeline-step-before-#{index}"
  defp card(index, "response"), do: "pipeline-step-after-#{index}"

  defp add_transformation(view, index, side, type) do
    name = "#{card(index, side)}-add-#{side}"
    view |> element("##{name}") |> render_change(%{name => type})
  end

  describe "a tenant admin" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "tenant_admin")}
    end

    test "previews the seeded pipeline on open, beside the form", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx.exchange.id))

      assert has_element?(view, "#pipeline-editor-with-preview #pipeline-editor-form")
      assert has_element?(view, "#pipeline-editor-with-preview #pipeline-preview")

      assert has_element?(
               view,
               "#pipeline-preview-view-exchange[href='/search?exchange_id=#{ctx.exchange.id}']"
             )

      # No click: the preview ran when the editor opened.

      assert has_element?(
               view,
               "#pipeline-preview-exchange",
               "POST https://preview.example.test/orders/7"
             )

      assert has_element?(view, "#pipeline-preview-match[data-matched='true']")
      assert has_element?(view, "#pipeline-preview-host[data-holds='true']")
      assert has_element?(view, "#pipeline-preview-condition-0[data-holds='true']")
      assert has_element?(view, "#pipeline-preview-condition-1[data-holds='true']")

      assert has_element?(
               view,
               "#pipeline-preview-request-url[data-changed='false']",
               "https://preview.example.test/orders/7"
             )

      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='content-type'][data-status='same']"
             )

      # No step is seeded, so there are no step outcomes yet.
      refute has_element?(view, "#pipeline-preview-request-steps")
      assert has_element?(view, "#pipeline-preview-response-status", "201")
      refute has_element?(view, "#pipeline-preview-directives")
      # No step, so no body transformation either: each body goes through
      # unchanged, shown on request behind a toggle, with nothing to diff.
      for side <- ["request", "response"] do
        assert has_element?(view, "#pipeline-preview-body-#{side}-section-status", "no body step")
        assert has_element?(view, "#pipeline-preview-body-#{side}-toggle", "Show body")
        assert has_element?(view, "#pipeline-preview-body-#{side}-passed.hidden")
        refute has_element?(view, "#pipeline-preview-body-#{side}-diff")
      end

      assert has_element?(view, "#pipeline-preview-body-request-passed-body", "qty")
      assert has_element?(view, "#pipeline-preview-body-response-passed-body", "ok")
    end

    test "updates as the editor changes: a header added, then a condition", ctx do
      {:ok, view, _html} = open_with_request_step(ctx.conn, ctx.exchange.id)

      assert has_element?(view, "#pipeline-preview-condition-0[data-holds='true']", "POST")

      refute has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='X-Preview']"
             )

      view
      |> element("#pipeline-step-before-0-add-request")
      |> render_change(%{"pipeline-step-before-0-add-request" => "headers"})

      view |> element("#pipeline-step-before-0-request-0-add-new") |> render_click()
      type_into(view, "pipeline-step-before-0-request-0-add-0-name", "X-Preview")
      type_into(view, "pipeline-step-before-0-request-0-add-0-value", "yes")

      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='X-Preview'][data-status='added']",
               "yes"
             )

      view
      |> element("#pipeline-condition-item_0 input[name='method_condition_item_0'][value='GET']")
      |> render_click()

      assert has_element?(view, "#pipeline-preview-match[data-matched='false']")
      assert has_element?(view, "#pipeline-preview-condition-0[data-holds='false']", "GET")
      assert has_element?(view, "#pipeline-preview-condition-1[data-holds='true']")

      # Nothing was saved.
      assert Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false) == []
    end

    test "updates as a step field is typed, without a blur", ctx do
      {:ok, view, _html} = open_with_request_step(ctx.conn, ctx.exchange.id)

      add_transformation(view, 0, "request", "path")
      type_into(view, "pipeline-step-before-0-request-0-new_path", "/orders/8")

      assert has_element?(
               view,
               "#pipeline-preview-request-url[data-changed='true']",
               "https://preview.example.test/orders/8"
             )

      type_into(view, "pipeline-step-before-0-request-0-new_path", "/orders/9")

      assert has_element?(
               view,
               "#pipeline-preview-request-url[data-changed='true']",
               "https://preview.example.test/orders/9"
             )
    end

    test "a URL Rewrite sends the preview to the target URL; Path Rewrite explains itself",
         ctx do
      {:ok, view, _html} = open_with_request_step(ctx.conn, ctx.exchange.id)

      add_transformation(view, 0, "request", "url")
      assert has_element?(view, "#pipeline-step-before-0-request-0-target_url-hint")

      type_into(
        view,
        "pipeline-step-before-0-request-0-target_url",
        "https://staging.example.test/v2?x=1"
      )

      assert has_element?(
               view,
               "#pipeline-preview-request-url[data-changed='true']",
               "https://staging.example.test/v2?x=1"
             )

      add_transformation(view, 0, "request", "path")

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-1-new_path-hint",
               "query string is kept"
             )

      refute render(view) =~ "$1"
    end

    test "a JSON field offers the source exchange's JSON paths of its side", ctx do
      {:ok, view, _html} = open_with_request_step(ctx.conn, ctx.exchange.id, "transform")

      # The request Transform step: the request body's paths.
      add_transformation(view, 0, "request", "json_remove")

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-field[phx-hook$='.SuggestInput'][data-suggestions*='$.qty']"
             )

      refute has_element?(
               view,
               "#pipeline-step-before-0-request-0-field[data-suggestions*='$.ok']"
             )

      # The hook's list goes in a container LiveView leaves alone.
      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-field-suggestions[phx-update='ignore']"
             )

      refute has_element?(view, "datalist")

      # A response Transform step: the response body's paths.
      add_step(view, "transform", 1, "response")

      add_transformation(view, 0, "response", "json_remove")

      assert has_element?(
               view,
               "#pipeline-step-after-0-response-0-field[phx-hook$='.SuggestInput'][data-suggestions*='$.ok']"
             )

      refute has_element?(
               view,
               "#pipeline-step-after-0-response-0-field[data-suggestions*='$.qty']"
             )
    end

    test "a Transform step in After on a GET exchange offers the response's paths",
         ctx do
      get_exchange =
        HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          method: "GET",
          url: "https://preview.example.test/forecast",
          status_code: 200,
          request_headers: %{"accept" => "application/json"},
          request_body_size: 0,
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"timezone":"GMT"}),
          response_content_type: "application/json",
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, view, _html} = live(ctx.conn, new_path(get_exchange.id))
      add_step(view, "transform", 0, "response")

      add_transformation(view, 0, "response", "json_remove")

      assert has_element?(
               view,
               "#pipeline-step-after-0-response-0-field[phx-hook$='.SuggestInput'][data-suggestions*='$.timezone']"
             )
    end

    test "a header name offers the source exchange's header names of its side", ctx do
      {:ok, view, _html} = open_with_request_step(ctx.conn, ctx.exchange.id)

      add_transformation(view, 0, "request", "headers")
      view |> element("#pipeline-step-before-0-request-0-modify-new") |> render_click()

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-modify-0-name[phx-hook$='.SuggestInput'][data-suggestions*='authorization']"
             )

      refute has_element?(
               view,
               "#pipeline-step-before-0-request-0-modify-0-name[data-suggestions*='server']"
             )

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-modify-0-name-suggestions[phx-update='ignore']"
             )

      # A recorded name shows its recorded value as the value's placeholder.
      type_into(view, "pipeline-step-before-0-request-0-modify-0-name", "Content-Type")

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-modify-0-value[placeholder='application/json'][value='']"
             )

      add_step(view, "rewrite", 1, "response")
      add_transformation(view, 0, "response", "headers")
      view |> element("#pipeline-step-after-0-response-0-remove-new") |> render_click()

      assert has_element?(
               view,
               "#pipeline-step-after-0-response-0-remove-0-name[phx-hook$='.SuggestInput'][data-suggestions*='server']"
             )

      refute has_element?(
               view,
               "#pipeline-step-after-0-response-0-remove-0-name[data-suggestions*='authorization']"
             )
    end

    test "a query parameter name offers the source exchange's query parameter names", ctx do
      exchange =
        HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          method: "GET",
          url: "https://preview.example.test/orders?Page=2&sort=asc",
          status_code: 200,
          request_headers: %{},
          response_headers: %{},
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, view, _html} = open_with_request_step(ctx.conn, exchange.id)

      add_transformation(view, 0, "request", "query")
      view |> element("#pipeline-step-before-0-request-0-remove-new") |> render_click()

      # Names as recorded, case kept.
      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-remove-0-name[data-suggestions*='Page'][data-suggestions*='sort']"
             )
    end

    test "previews an unsaved host pattern", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx.exchange.id))

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"host_pattern" => "other.example.test"}})
      |> render_change()

      assert has_element?(view, "#pipeline-preview-host[data-holds='false']")
      assert has_element?(view, "#pipeline-preview-match[data-matched='false']")
    end

    test "reads the exchange once; Refresh reads it again", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx.exchange.id))
      assert has_element?(view, "#pipeline-preview-match[data-matched='true']")

      Ash.destroy!(ctx.exchange, authorize?: false, tenant: ctx.tenant.id)

      # The change re-runs the preview against the exchange the editor read
      # on open, not a fresh read.
      view
      |> element("#pipeline-condition-item_0 input[name='method_condition_item_0'][value='GET']")
      |> render_click()

      assert has_element?(view, "#pipeline-preview-condition-0[data-holds='false']", "GET")
      refute has_element?(view, "#pipeline-preview-gone")

      log = capture_log(fn -> run_preview(view) end)

      assert has_element?(view, "#pipeline-preview-gone")
      refute has_element?(view, "#pipeline-preview-result")
      assert log =~ "is no longer stored"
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
  end

  describe "step descriptions" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "tenant_admin")}
    end

    test "show under their step in the preview's step lists", %{conn: conn, exchange: exchange} do
      {:ok, view, _html} = open_with_request_step(conn, exchange.id)
      refute has_element?(view, "#pipeline-preview-request-steps-1-description")

      [_, key] =
        Regex.run(
          ~r/name="step_description\[([^\]]+)\]"/,
          view |> element("#pipeline-step-before-0-description") |> render()
        )

      view
      |> element("#pipeline-step-before-0-description")
      |> render_change(%{
        "_target" => ["step_description", key],
        "step_description" => %{key => "Tags staging traffic"}
      })

      assert view |> element("#pipeline-preview-request-steps-1") |> render() =~ "rewrite-1"

      assert view |> element("#pipeline-preview-request-steps-1-description") |> render() =~
               "Tags staging traffic"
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
