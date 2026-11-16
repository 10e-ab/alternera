defmodule AlterneraProxyWeb.PipelinesLive.EditorColumnsTest do
  @moduledoc """
  The pipeline editor's collapsible columns: Details (settings and
  conditions), Pipeline (the steps) and, with a
  preview, Preview. Collapsing is the `EditorColumns` hook's and CSS's
  (client side); the server renders the controls, each with a fixed
  aria-expanded, and keeps every column's content in the DOM so the form
  submits all of its fields whatever is collapsed.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Proxy.HttpExchange

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://columns.example.test/items",
        status_code: 200,
        request_headers: %{"accept" => "application/json"},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, exchange: exchange, conn: conn}
  end

  defp sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  defp assert_column_controls(view, column, label) do
    content = "pipeline-editor-#{column}-content"

    assert has_element?(
             view,
             "#pipeline-editor-collapse-#{column}[role='button'][tabindex='0']" <>
               "[data-editor-toggle='#{column}'][aria-expanded='true']" <>
               "[aria-controls='#{content}'][aria-label='Collapse #{label}']"
           )

    assert has_element?(
             view,
             "#pipeline-editor-expand-#{column}[role='button'][tabindex='0']" <>
               "[data-editor-toggle='#{column}'][aria-expanded='false']" <>
               "[aria-controls='#{content}'][aria-label='Expand #{label}']"
           )

    # The strip stays in view while the column beside it scrolls; the
    # content cannot widen its grid track.
    assert has_element?(view, "#pipeline-editor-expand-#{column}.sticky")
    assert has_element?(view, "##{content}.min-w-0")

    # The collapse control sits in the content it hides; the strip beside it.
    assert has_element?(view, "##{content} #pipeline-editor-collapse-#{column}")

    assert has_element?(
             view,
             "[data-editor-column='#{column}'] > #pipeline-editor-expand-#{column}"
           )
  end

  test "without an exchange: all three columns, the Preview empty", ctx do
    {:ok, view, _html} =
      live(
        sign_in(ctx.conn, ctx.tenant, "tenant_admin"),
        "/pipelines/new/flow?pipeline_layout=parallel"
      )

    assert has_element?(view, "#pipeline-editor[phx-hook='EditorColumns']")

    assert_column_controls(view, "details", "Details")
    assert_column_controls(view, "pipeline", "Pipeline")

    assert_column_controls(view, "preview", "Preview")

    # A new pipeline: link an exchange to preview against.
    assert has_element?(
             view,
             "#pipeline-editor-with-preview #pipeline-editor-preview-content #pipeline-preview-empty",
             "Link an exchange in Details"
           )

    refute has_element?(view, "#pipeline-preview")
    refute has_element?(view, "#pipeline-preview-selector")

    # The server never renders the collapsed set; the hook owns it.
    refute has_element?(view, "#pipeline-editor[data-collapsed]")

    # Contents stay in the form, inside their columns.
    assert has_element?(
             view,
             "#pipeline-editor-form #pipeline-editor-details-content #pipeline_name"
           )

    assert has_element?(
             view,
             "#pipeline-editor-form #pipeline-editor-pipeline-content #pipeline-steps"
           )
  end

  test "with a preview: all three columns collapse", ctx do
    path =
      "/pipelines/new/flow?pipeline_layout=parallel&" <>
        URI.encode_query(from_exchange: ctx.exchange.id)

    {:ok, view, _html} = live(sign_in(ctx.conn, ctx.tenant, "tenant_admin"), path)

    refute has_element?(view, "#pipeline-preview-empty")
    assert_column_controls(view, "details", "Details")
    assert_column_controls(view, "pipeline", "Pipeline")
    assert_column_controls(view, "preview", "Preview")

    assert has_element?(
             view,
             "#pipeline-editor-with-preview #pipeline-editor-preview-column #pipeline-editor-preview-content #pipeline-preview"
           )
  end

  test "the preview's sections collapse on the client, remembered per browser", ctx do
    path =
      "/pipelines/new/flow?pipeline_layout=parallel&" <>
        URI.encode_query(from_exchange: ctx.exchange.id)

    {:ok, view, _html} = live(sign_in(ctx.conn, ctx.tenant, "tenant_admin"), path)

    for {section, title, key, content} <- [
          {"match", "Match", "match", "pipeline-preview-match"},
          {"request", "Request", "request", "pipeline-preview-request"},
          {"response", "Response", "response", "pipeline-preview-response"}
        ] do
      id = "pipeline-preview-#{section}-section"

      assert has_element?(
               view,
               "button##{id}-toggle[phx-hook='RememberCollapse']" <>
                 "[data-remember='pipelinePreview.#{key}'][aria-expanded='true']" <>
                 "[aria-controls='#{id}-content'][aria-label='Collapse #{title}']" <>
                 "[phx-click]"
             )

      assert has_element?(view, "##{id}-content ##{content}")
    end

    # The match badge sits beside the title, so it shows collapsed too.
    assert has_element?(
             view,
             "h3 > #pipeline-preview-match-section-toggle + #pipeline-preview-match-badge"
           )
  end

  test "the editor heading and every column's header row stay put", ctx do
    path =
      "/pipelines/new/flow?pipeline_layout=parallel&" <>
        URI.encode_query(from_exchange: ctx.exchange.id)

    {:ok, view, _html} = live(sign_in(ctx.conn, ctx.tenant, "tenant_admin"), path)

    # Sticks 1rem above the body's content and carries that much padding
    # itself, so the modal body's top padding, which a sticky element at
    # `top-0` would leave open, is covered too.
    assert has_element?(
             view,
             "#pipeline-editor > #pipeline-editor-heading.sticky.pt-4.z-20" <>
               "[class*='top-[calc(var(--alternera-editor-top,0px)-1rem)]']"
           )

    # Opaque, so what scrolls under them does not show through.
    assert has_element?(view, "#pipeline-editor-heading.bg-white")

    # Each section's header sticks under the Steps header while its steps
    # scroll, so the section a step sits in stays in view.
    for name <- ~w(before implementation after on_error) do
      assert has_element?(view, "#pipeline-section-#{name} > div.sticky")
    end

    for {content, control} <- [
          {"details", "#pipeline-editor-collapse-details"},
          {"pipeline", "#pipeline-editor-collapse-pipeline"},
          {"preview", "#pipeline-editor-collapse-preview"}
        ] do
      assert has_element?(
               view,
               "#pipeline-editor-#{content}-content [data-editor-header].sticky.z-10.bg-white #{control}"
             )
    end
  end

  test "a read-only member can collapse columns too", ctx do
    pipeline =
      AlterneraProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Columns #{System.unique_integer([:positive])}",
          host_pattern: "columns.example.test",
          priority: 100,
          enabled: true,
          conditions: [],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )
      |> Ash.create!(tenant: ctx.tenant.id)

    {:ok, view, _html} =
      live(
        sign_in(ctx.conn, ctx.tenant, "log_viewer"),
        "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel"
      )

    assert has_element?(view, "fieldset#pipeline-editor-fields[disabled]")
    # Spans, not buttons: the disabled fieldset does not disable them.
    assert has_element?(
             view,
             "fieldset#pipeline-editor-fields span#pipeline-editor-collapse-details"
           )

    assert has_element?(
             view,
             "fieldset#pipeline-editor-fields span#pipeline-editor-expand-pipeline"
           )
  end
end
