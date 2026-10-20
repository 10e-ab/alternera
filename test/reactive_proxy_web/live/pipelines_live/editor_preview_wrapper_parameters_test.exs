defmodule ReactiveProxyWeb.PipelinesLive.EditorPreviewWrapperParametersTest do
  @moduledoc """
  The editor of a wrapper whose inner pipeline filled an inner parameter
  on the previewed exchange (spec 059 FR-027, Q10): the preview's Inputs
  block lists it in the inner group as `wrapper.<name>`, never the
  reserved key the values are held under (`Location.outer_key/0`) as a
  variable; the preview runs After with it (read as `input.<name>`), and
  with what is typed over it; a step's variables show it as
  `wrapper.<name>` too; the Reads variables line does not name the
  reserved key either.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache.
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.MaskingFixtures
  alias ReactiveProxy.PipelineFactory
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Proxy.HttpExchange

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Wrapper parameters #{System.unique_integer([:positive])}"})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://wrapper-parameters.example.test/health",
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
        parameters: [
          %{"name" => "health", "required" => false, "type" => "text", "kind" => "inner"}
        ],
        implementation: [%{"id" => "continue", "plugin" => "continue", "settings" => %{}}],
        after: [
          script("health-header", "return input.health", %{
            "target" => %{"in" => "response_headers", "name" => "x-health"}
          }),
          script("visit", "return vars.visit", %{
            "target" => %{"in" => "response_headers", "name" => "x-visit"}
          })
        ],
        source_exchange_id: exchange.id
      })

    endpoint =
      create(tenant, 100, %{
        before: [
          script("check", "return 'up'", %{
            "target" => %{"in" => "outer", "name" => "health"}
          })
        ],
        implementation: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "ok"}
          }
        ],
        source_exchange_id: exchange.id
      })

    execution(tenant, exchange, wrapper, 0, [])

    execution(tenant, exchange, endpoint, 1, [
      %{
        "path" => "before/0",
        "outcome" => "applied",
        "vars" => %{"visit" => "v-1", "@outer" => %{"health" => "up"}}
      }
    ])

    conn = log_in_user(conn, MaskingFixtures.member(tenant, :tenant_admin))
    {:ok, conn: conn, wrapper: wrapper, endpoint: endpoint}
  end

  defp script(id, source, extra),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, extra)
    }

  defp create(tenant, priority, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Wrapper parameters #{priority} #{System.unique_integer([:positive])}",
          host_pattern: "wrapper-parameters.example.test",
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

  defp open(ctx, pipeline \\ nil) do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{(pipeline || ctx.wrapper).id}/edit")
    view
  end

  test "the inner group lists the inner parameter by its name, not the reserved key", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-preview-input-inner-visit-value[value='v-1']")
    assert has_element?(view, "#pipeline-preview-input-inner-outer-health-value[value='up']")
    assert has_element?(view, "#pipeline-preview-input-inner-outer-health", "outer.health")
    refute has_element?(view, "[id*='@wrapper']")
    refute render(view) =~ "@outer"
  end

  test "the preview runs After with the inner parameter, and with what is typed over it",
       ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-preview", "x-health")
    assert has_element?(view, "#pipeline-preview", "up")

    view
    |> form("#pipeline-preview-inputs-form", %{
      "inputs" => %{"inner" => %{"outer.health" => "down"}}
    })
    |> render_change()

    assert has_element?(view, "#pipeline-preview-input-inner-outer-health[data-edited='true']")
    assert has_element?(view, "#pipeline-preview", "down")
    refute render(view) =~ "@outer"
  end

  test "a step's variables in the preview show the inner parameter by its name", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-preview [data-var='outer.health']", "up")
    refute has_element?(view, "#pipeline-preview [data-var='@wrapper']")
  end

  test "Reads variables names the variable read, never the reserved key", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-var-read-visit[data-unset='false']")
    refute has_element?(view, "[id='pipeline-var-read-@wrapper']")
  end

  test "the Response section's outputs list what the exchange ends with", ctx do
    view = open(ctx)

    # The wrapper sets neither: both came in from the inner pipeline.
    assert has_element?(
             view,
             "#pipeline-preview-output-outer-health[data-written='false']",
             "outer.health"
           )

    assert has_element?(view, "#pipeline-preview-output-outer-health", "up")
    assert has_element?(view, "#pipeline-preview-output-var-visit[data-written='false']", "v-1")
    # The recording ended the same way: nothing differs.
    refute has_element?(view, "#pipeline-preview-outputs-content [data-differs='true']")
    refute render(view) =~ "@wrapper"
  end

  test "a wrapper parameter the pipeline's own step writes is marked set here", ctx do
    view = open(ctx, ctx.endpoint)

    assert has_element?(
             view,
             "#pipeline-preview-output-outer-health[data-written='true']",
             "up"
           )

    # The recording ended with the inner pipeline's variable too, which
    # this pipeline alone does not set.
    assert has_element?(
             view,
             "#pipeline-preview-output-var-visit[data-differs='true'] [data-column='recorded']",
             "v-1"
           )

    assert has_element?(
             view,
             "#pipeline-preview-output-var-visit [data-column='preview']",
             "not set"
           )
  end

  test "on the way out, the wrapper's After runs on the endpoint's answer", ctx do
    view = open(ctx, ctx.endpoint)
    block = "#pipeline-preview-way-out-#{ctx.wrapper.id}"

    assert has_element?(view, block, ctx.wrapper.name)
    assert has_element?(view, "#{block}-steps", "health-header")

    # The wrapper read the parameter the endpoint wrote, as on traffic.
    assert has_element?(view, "#pipeline-preview-way-out-headers", "x-health")
    assert has_element?(view, "#pipeline-preview-way-out-headers", "up")
    assert has_element?(view, "#pipeline-preview-way-out-section-changes", "header")
  end

  test "the wrapper's own editor has nothing outside it to run", ctx do
    view = open(ctx)
    refute has_element?(view, "#pipeline-preview-way-out-section")
  end

  test "Inputs say who set each value, and the outputs sit in their own box", ctx do
    view = open(ctx)

    assert has_element?(
             view,
             "#pipeline-preview-input-inner-visit [data-by='#{ctx.endpoint.name}']",
             "set by"
           )

    assert has_element?(view, "#pipeline-preview-to-others #pipeline-preview-outputs-content")

    refute has_element?(
             view,
             "#pipeline-preview-response-section-content #pipeline-preview-outputs-content"
           )
  end

  test "on the way out each pipeline is a folded row with its steps inside", ctx do
    view = open(ctx, ctx.endpoint)
    row = "details#pipeline-preview-way-out-#{ctx.wrapper.id}"

    assert has_element?(view, "#{row}:not([open]) summary", "health-header")
    assert has_element?(view, "#{row} #pipeline-preview-way-out-#{ctx.wrapper.id}-steps")
  end

  test "Inputs hold Values and, for the pipelines outside, On the way in", ctx do
    view = open(ctx, ctx.endpoint)

    assert has_element?(view, "#pipeline-preview-inputs #pipeline-preview-way-in-section-toggle")

    assert has_element?(
             view,
             "details#pipeline-preview-way-in-#{ctx.wrapper.id} summary",
             ctx.wrapper.name
           )

    # The wrapper's own editor has nothing outside it.
    refute has_element?(open(ctx), "#pipeline-preview-way-in-section-toggle")
  end

  test "an Implementation's answer says its own steps make it, and where it goes out", ctx do
    view = open(ctx, ctx.endpoint)
    stop = "#pipeline-preview-request-stop[data-stop='respond']"

    assert has_element?(view, stop, "Answered by step answer: status 200")
    assert has_element?(view, stop, "This pipeline's own steps make the response.")
    assert has_element?(view, stop, "It goes back out through 1 pipeline: see On the way out.")
    refute has_element?(view, stop, "upstream")
  end
end
