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

  What follows the tenant's settings (the body-transformation gate, on and
  off, the masking a log viewer sees) the LiveView reads from this test's
  own settings cache instance: the tenant is created with the gate off, and
  a test that wants it on turns it on with `update_tenant_and_sync/2` last.

  The saved pipeline's preview, the bodies, a log viewer and the tree are
  in `AlterneraWeb.PipelinesLive.EditorPreviewResultsTest`; the two files
  share `AlterneraWeb.EditorPreviewHelpers` and run side by side.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ExUnit.CaptureLog
  import AlterneraWeb.EditorPreviewHelpers
  import Alternera.TestHelpers, only: [assert_eventually: 2]

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange

  setup :setup_editor_preview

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

      # The preview runs in the background (`start_async`): wait for it.
      assert_eventually(
        fn ->
          render_async(view, 10_000)

          assert has_element?(
                   view,
                   "#pipeline-preview-request-url[data-changed='true']",
                   "https://preview.example.test/orders/8"
                 )
        end,
        timeout: 10_000
      )

      type_into(view, "pipeline-step-before-0-request-0-new_path", "/orders/9")

      assert_eventually(
        fn ->
          render_async(view, 10_000)

          assert has_element?(
                   view,
                   "#pipeline-preview-request-url[data-changed='true']",
                   "https://preview.example.test/orders/9"
                 )
        end,
        timeout: 10_000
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
end
