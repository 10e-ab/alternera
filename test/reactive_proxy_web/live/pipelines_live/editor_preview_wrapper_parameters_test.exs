defmodule ReactiveProxyWeb.PipelinesLive.EditorPreviewWrapperParametersTest do
  @moduledoc """
  The editor of a wrapper whose inner pipeline filled a wrapper parameter
  on the previewed exchange (spec 059 FR-027, Q10): the preview's Inputs
  block lists it in the inner group as `wrapper.<name>`, never the
  reserved key the values are held under (`Location.wrapper_key/0`) as a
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
          %{"name" => "health", "required" => false, "type" => "text", "kind" => "wrapper"}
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
            "target" => %{"in" => "wrapper", "name" => "health"}
          })
        ],
        implementation: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "ok"}
          }
        ]
      })

    execution(tenant, exchange, wrapper, 0, [])

    execution(tenant, exchange, endpoint, 1, [
      %{
        "path" => "before/0",
        "outcome" => "applied",
        "vars" => %{"visit" => "v-1", "@wrapper" => %{"health" => "up"}}
      }
    ])

    conn = log_in_user(conn, MaskingFixtures.member(tenant, :tenant_admin))
    {:ok, conn: conn, wrapper: wrapper}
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

  defp open(ctx) do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.wrapper.id}/edit")
    view
  end

  test "the inner group lists the wrapper parameter by its name, not the reserved key", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-preview-input-inner-visit-value[value='v-1']")
    assert has_element?(view, "#pipeline-preview-input-inner-wrapper-health-value[value='up']")
    assert has_element?(view, "#pipeline-preview-input-inner-wrapper-health", "wrapper.health")
    refute has_element?(view, "[id*='@wrapper']")
    refute render(view) =~ "@wrapper"
  end

  test "the preview runs After with the wrapper parameter, and with what is typed over it",
       ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-preview", "x-health")
    assert has_element?(view, "#pipeline-preview", "up")

    view
    |> form("#pipeline-preview-inputs-form", %{
      "inputs" => %{"inner" => %{"wrapper.health" => "down"}}
    })
    |> render_change()

    assert has_element?(view, "#pipeline-preview-input-inner-wrapper-health[data-edited='true']")
    assert has_element?(view, "#pipeline-preview", "down")
    refute render(view) =~ "@wrapper"
  end

  test "a step's variables in the preview show the wrapper parameter by its name", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-preview [data-var='wrapper.health']", "up")
    refute has_element?(view, "#pipeline-preview [data-var='@wrapper']")
  end

  test "Reads variables names the variable read, never the reserved key", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-var-read-visit[data-unset='false']")
    refute has_element?(view, "[id='pipeline-var-read-@wrapper']")
  end
end
