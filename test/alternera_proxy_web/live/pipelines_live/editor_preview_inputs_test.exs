defmodule AlterneraProxyWeb.PipelinesLive.EditorPreviewInputsTest do
  @moduledoc """
  The editor for a pipeline nested in a cascade (spec 063 S3, E8, E9):

    * a pipeline's variables are its own: the preview's Inputs block lists
      none of the variables the other pipelines wrote on the exchange
      (`Pipelines.PreviewInputs`), and the preview runs After with the
      pipeline's own;
    * the Reads variables line names what its steps read and checks it
      against this pipeline's own writes (`Pipelines.VarRefs`);
    * a Script step that reads and writes no body says it runs on the
      head, not that it holds the body.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange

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
          "before" => [
            script("set-own", "return 'mine'", %{"target" => %{"in" => "vars", "name" => "own"}})
          ],
          "after" => [
            script("own-header", "return vars.own", %{
              "target" => %{"in" => "response_headers", "name" => "x-own"}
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

  defp continue, do: %{"id" => "continue", "type" => "continue"}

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
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    view
  end

  test "the Inputs block lists none of the other pipelines' variables (E9)", ctx do
    view = open(ctx)

    refute has_element?(view, "#pipeline-preview-input-start-request_id")
    refute has_element?(view, "#pipeline-preview-input-inner-health")
  end

  test "the preview runs After with the pipeline's own variable", ctx do
    view = open(ctx)

    assert render(view) =~ "x-own"
    assert has_element?(view, "#pipeline-preview", "mine")
  end

  test "Reads variables checks a name against this pipeline's own writes (E8)", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-var-read-own[data-unset='false']")
    refute has_element?(view, "#pipeline-var-read-health")
  end

  test "a Script step that reads and writes no body runs on the head", ctx do
    view = open(ctx)

    assert has_element?(view, "#pipeline-step-after-0-head", "runs on the head")
    refute has_element?(view, "#pipeline-step-after-0-holds")
  end
end
