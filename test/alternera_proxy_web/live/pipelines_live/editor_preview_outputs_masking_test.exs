defmodule AlterneraProxyWeb.PipelinesLive.EditorPreviewOutputsMaskingTest do
  @moduledoc """
  A variable a recorded step wrote from a masked response header (its
  summary's `header_vars`, `PreviewInputs`' `marks`) is masked as that
  header wherever the editor's preview shows it to a viewer who may not
  see unmasked values: the Outputs block's Recorded column. The variable
  is the pipeline's own (spec 063 S3): another pipeline's never shows.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, so the tenant's mask lists have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange

  @mask DataMasker.mask_value()
  @secret "Bearer tok-from-header"

  setup do
    tenant =
      create_tenant(%{
        name: "Outputs masking #{System.unique_integer([:positive])}",
        mask_headers: ["authorization"],
        allow_filter_on_masked_data: false
      })

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://outputs-mask.example.test/health",
        status_code: 200,
        request_headers: %{"accept" => "application/json"},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    wrapper =
      create(tenant, 50, %{
        implementation: [%{"id" => "continue", "type" => "continue"}],
        source_exchange_id: exchange.id
      })

    endpoint = create(tenant, 100, %{})

    # The pipeline's own Request step wrote the upstream's Authorization
    # header into `token`.
    execution(tenant, exchange, wrapper, 0, [
      %{
        "path" => "before/0",
        "outcome" => "applied",
        "vars" => %{
          "token" => @secret,
          "event" => ~s({"id":"evt_1"}),
          "doc" => "<a><b>1</b></a>",
          "plain" => "[not json]"
        },
        "summary" => %{"header_vars" => %{"token" => "authorization"}}
      }
    ])

    execution(tenant, exchange, endpoint, 1, [])

    update_tenant_and_sync(tenant, %{body_transformations_enabled: true})

    {:ok, tenant: tenant, wrapper: wrapper}
  end

  defp create(tenant, priority, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Outputs masking #{priority} #{System.unique_integer([:positive])}",
          host_pattern: "outputs-mask.example.test",
          priority: priority,
          enabled: true,
          conditions: [],
          before: [],
          implementation: [],
          after: [],
          on_error: []
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp execution(tenant, exchange, pipeline, order, steps) do
    PipelineFactory.insert_pipeline_execution(%{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      summary: %{"format" => 2, "pipeline_order" => order, "steps" => steps}
    })
  end

  test "the header-derived variable is masked in the Recorded column", ctx do
    user = MaskingFixtures.member(ctx.tenant, "log_viewer")

    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, user),
        "/pipelines/#{ctx.wrapper.id}/flow?pipeline_layout=parallel"
      )

    refute has_element?(view, "#pipeline-preview-input-inner-token")

    assert has_element?(
             view,
             "#pipeline-preview-output-var-token [data-column='recorded']",
             @mask
           )

    refute render(element(view, "#pipeline-preview")) =~ "tok-from-header"
  end

  test "a JSON or XML value is shown formatted in the body viewer", ctx do
    user = MaskingFixtures.member(ctx.tenant, "log_viewer")

    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, user),
        "/pipelines/#{ctx.wrapper.id}/flow?pipeline_layout=parallel"
      )

    assert has_element?(
             view,
             "pre#pipeline-preview-output-var-event-recorded[data-is-json='true']",
             ~s("id": "evt_1")
           )

    assert has_element?(
             view,
             "pre#pipeline-preview-output-var-doc-recorded[data-is-xml='true']",
             "<b>1</b>"
           )

    # Bracketed, not JSON: it stays a line of text.
    refute has_element?(view, "pre#pipeline-preview-output-var-plain-recorded")

    assert has_element?(
             view,
             "#pipeline-preview-output-var-plain span[data-column='recorded']",
             "[not json]"
           )
  end
end
