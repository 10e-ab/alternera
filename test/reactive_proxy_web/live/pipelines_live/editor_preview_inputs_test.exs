defmodule ReactiveProxyWeb.PipelinesLive.EditorPreviewInputsTest do
  @moduledoc """
  The editor for a pipeline nested in a cascade:

    * the preview's Inputs block lists the variables the other pipelines
      gave it on the exchange (`Pipelines.PreviewInputs`): the outer ones'
      at the start, the inner ones' at its Continue, and the preview runs
      with them, so an After step reading what an inner pipeline set
      works; a value typed over one runs instead, and Reset goes back;
    * the Reads variables line names what its steps read and flags a name
      nothing sets (`Pipelines.VarRefs`);
    * a Script step that reads and writes no body says it runs on the
      head, not that it holds the body.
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
    tenant = create_tenant(%{name: "Inputs #{System.unique_integer([:positive])}"})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://nested.example.test/health",
        status_code: 200,
        request_headers: %{"accept" => "application/json"},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    inner =
      nested(tenant, 100, %{
        "before" => [
          script("check", "return 'up'", %{"target" => %{"in" => "vars", "name" => "health"}})
        ],
        "implementation" => [continue()]
      })

    outer = nested(tenant, 10, %{"implementation" => [continue()]})

    pipeline =
      nested(
        tenant,
        50,
        %{
          "implementation" => [continue()],
          "after" => [
            script("health-header", "return vars.health", %{
              "target" => %{"in" => "response_headers", "name" => "x-health"}
            }),
            script("ghost", "return vars.nowhere", %{
              "target" => %{"in" => "response_headers", "name" => "x-ghost"}
            })
          ]
        },
        exchange.id
      )

    execution(tenant, exchange, outer, 0, [entry("before/0", %{"request_id" => "r-1"})])

    execution(tenant, exchange, inner, 1, [
      entry("before/0", %{"request_id" => "r-1", "health" => "up"})
    ])

    conn = log_in_user(conn, MaskingFixtures.member(tenant, :tenant_admin))
    {:ok, conn: conn, tenant: tenant, pipeline: pipeline}
  end

  defp continue, do: %{"id" => "continue", "plugin" => "continue", "settings" => %{}}

  defp script(id, source, extra),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, extra)
    }

  defp nested(tenant, priority, sections, source_exchange_id \\ nil) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Nested #{priority} #{System.unique_integer([:positive])}",
          host_pattern: "nested.example.test",
          priority: priority,
          enabled: true,
          conditions: [],
          before: [],
          implementation: [],
          after: [],
          on_error: [],
          source_exchange_id: source_exchange_id
        },
        Map.new(sections, fn {k, v} -> {String.to_existing_atom(k), v} end)
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp entry(path, vars), do: %{"path" => path, "outcome" => "applied", "vars" => vars}

  defp execution(tenant, exchange, pipeline, order, steps) do
    PipelineFactory.insert_pipeline_execution(%{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      summary: %{"format" => 2, "pipeline_order" => order, "steps" => steps}
    })
  end

  defp open(ctx) do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")
    view
  end

  test "the Inputs block lists what the outer and the inner pipelines set", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-preview-inputs")

    assert has_element?(
             view,
             "#pipeline-preview-input-start-request_id-value[value='r-1']"
           )

    assert has_element?(view, "#pipeline-preview-input-inner-health-value[value='up']")
    refute has_element?(view, "#pipeline-preview-input-inner-request_id")
  end

  test "the preview runs After with what the inner pipeline set, and with what is typed over it",
       ctx do
    view = open(ctx)

    assert render(view) =~ "x-health"
    assert has_element?(view, "#pipeline-preview", "up")

    view
    |> form("#pipeline-preview-inputs-form", %{"inputs" => %{"inner" => %{"health" => "down"}}})
    |> render_change()

    assert has_element?(view, "#pipeline-preview-input-inner-health[data-edited='true']")
    assert has_element?(view, "#pipeline-preview", "down")

    view |> element("#pipeline-preview-inputs-reset") |> render_click()

    assert has_element?(view, "#pipeline-preview-input-inner-health[data-edited='false']")
    refute has_element?(view, "#pipeline-preview-inputs-reset")
  end

  test "Reads variables names what the steps read and flags a name nothing sets", ctx do
    view = open(ctx)

    # The inner pipeline writes `health`.
    assert has_element?(view, "#pipeline-var-read-health[data-unset='false']")
    assert has_element?(view, "#pipeline-var-read-nowhere[data-unset='true']", "not set anywhere")
  end

  test "a Script step that reads and writes no body runs on the head", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-step-after-0-head", "runs on the head")
    refute has_element?(view, "#pipeline-step-after-0-holds")
  end
end
