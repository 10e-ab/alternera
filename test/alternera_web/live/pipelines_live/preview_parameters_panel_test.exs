defmodule AlterneraWeb.PipelinesLive.PreviewParametersPanelTest do
  @moduledoc """
  The editor's preview of a pipeline another calls (spec 059 FR-009): the
  Inputs block has a Parameters group (`#pipeline-preview-parameters`), a
  field per declared parameter in order (or per input the steps read, for
  a pipeline that declares nothing), each started from what a recorded
  call on the exchange passed, else its default. "Run as a call" binds
  them as a call does; a typed value re-runs the preview, Reset goes back,
  a required one left empty fails the run with its input_error, and the
  switch off runs the pipeline without them. A pipeline nothing can call
  (no declaration, no input read) has no such group.
  """

  # The editor reads the body transformations setting from the
  # application-wide settings cache, which holds no entry for this test's
  # tenant: it reads the default, off, as the tenant is created.
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange

  @declared [
    %{"name" => "name", "required" => true, "type" => "text", "description" => "Who to greet"},
    %{"name" => "greeting", "required" => false, "type" => "text", "default" => "Hello"}
  ]

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Preview Params #{System.unique_integer([:positive])}"})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://params.example.test/greet",
        status_code: 200,
        request_headers: %{"accept" => "text/plain"},
        response_headers: %{"content-type" => "text/plain"},
        response_text_body: "upstream",
        response_content_type: "text/plain",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    conn = log_in_user(conn, MaskingFixtures.member(tenant, :tenant_admin))
    {:ok, conn: conn, tenant: tenant, exchange: exchange}
  end

  defp create_pipeline(ctx, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "Params #{System.unique_integer([:positive])}",
          host_pattern: "params.example.test",
          priority: 50,
          enabled: true,
          conditions: [],
          before: [],
          implementation: [],
          after: [],
          on_error: [],
          source_exchange_id: ctx.exchange.id
        },
        attrs
      ),
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp respond(body),
    do: [
      %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200, "body" => body}}
    ]

  defp greeter(ctx),
    do:
      create_pipeline(ctx, %{
        parameters: @declared,
        implementation: respond("${input.greeting} ${input.name}!")
      })

  # A caller's execution on the exchange whose Call step passed `inputs`
  # to `callee`.
  defp recorded_call(ctx, callee, inputs) do
    caller = create_pipeline(ctx, %{priority: 10, source_exchange_id: nil})

    PipelineFactory.insert_pipeline_execution(%{
      tenant_id: ctx.tenant.id,
      pipeline_id: caller.id,
      exchange_id: ctx.exchange.id,
      summary: %{
        "format" => 2,
        "pipeline_order" => 0,
        "steps" => [
          %{
            "path" => "implementation/0",
            "outcome" => "applied",
            "plugin" => "call",
            "summary" => %{"pipeline_id" => callee.id},
            "inputs" => inputs
          }
        ]
      }
    })
  end

  defp open(ctx, pipeline) do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  defp change(view, inputs) do
    view
    |> form("#pipeline-preview-inputs-form", %{"inputs" => inputs})
    |> render_change()
  end

  test "a declaring pipeline lists its parameters in order, a default as the value", ctx do
    view = open(ctx, greeter(ctx))

    assert has_element?(view, "#pipeline-preview-parameters")
    assert has_element?(view, "#pipeline-preview-as-call[checked]")

    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#pipeline-preview-parameters [data-parameter]")
      |> LazyHTML.attribute("data-parameter")

    assert ids == ["name", "greeting"]

    assert has_element?(view, "#pipeline-preview-param-name", "required")
    assert has_element?(view, "#pipeline-preview-param-name", "Who to greet")
    assert has_element?(view, "#pipeline-preview-param-name-value[value='']")
    assert has_element?(view, "#pipeline-preview-param-greeting-value[value='Hello']")
    assert has_element?(view, "#pipeline-preview-param-greeting[data-source='default']")
    refute has_element?(view, "#pipeline-preview-param-greeting", "required")
  end

  test "a required parameter left empty fails the preview with its input_error", ctx do
    view = open(ctx, greeter(ctx))

    assert has_element?(view, "#pipeline-preview", "name is required by")
  end

  test "a recorded call's values are the fields' values, and the preview runs with them", ctx do
    pipeline = greeter(ctx)
    recorded_call(ctx, pipeline, %{"name" => "Ada"})
    view = open(ctx, pipeline)

    assert has_element?(view, "#pipeline-preview-param-name-value[value='Ada']")
    assert has_element?(view, "#pipeline-preview-param-name[data-source='recorded']")
    assert has_element?(view, "#pipeline-preview-param-name", "recorded")
    assert has_element?(view, "#pipeline-preview", "Hello Ada!")
  end

  test "a typed value re-runs the preview with it, and Reset goes back", ctx do
    pipeline = greeter(ctx)
    recorded_call(ctx, pipeline, %{"name" => "Ada"})
    view = open(ctx, pipeline)

    change(view, %{"as_call" => "true", "call" => %{"name" => "Bea", "greeting" => "Hi"}})

    assert has_element?(view, "#pipeline-preview-param-name[data-edited='true']")
    assert has_element?(view, "#pipeline-preview", "Hi Bea!")

    view |> element("#pipeline-preview-inputs-reset") |> render_click()

    assert has_element?(view, "#pipeline-preview-param-name[data-edited='false']")
    assert has_element?(view, "#pipeline-preview-param-name-value[value='Ada']")
    assert has_element?(view, "#pipeline-preview", "Hello Ada!")
  end

  test "an emptied field passes nothing, so the default applies", ctx do
    pipeline = greeter(ctx)
    recorded_call(ctx, pipeline, %{"name" => "Ada", "greeting" => "Howdy"})
    view = open(ctx, pipeline)

    assert has_element?(view, "#pipeline-preview", "Howdy Ada!")

    change(view, %{"as_call" => "true", "call" => %{"name" => "Ada", "greeting" => ""}})

    assert has_element?(view, "#pipeline-preview", "Hello Ada!")
  end

  test "with Run as a call off the preview runs without the parameters", ctx do
    view = open(ctx, greeter(ctx))
    assert has_element?(view, "#pipeline-preview", "name is required by")

    change(view, %{"as_call" => "false", "call" => %{"name" => "", "greeting" => "Hello"}})

    refute has_element?(view, "#pipeline-preview-as-call[checked]")
    refute has_element?(view, "#pipeline-preview", "name is required by")
    refute has_element?(view, "#pipeline-preview", "Hello !")
  end

  test "a pipeline that only reads inputs gets a text field each, the switch off", ctx do
    view = open(ctx, create_pipeline(ctx, %{implementation: respond("Hi ${input.who}")}))

    assert has_element?(view, "#pipeline-preview-param-who-value")
    refute has_element?(view, "#pipeline-preview-as-call[checked]")

    change(view, %{"as_call" => "true", "call" => %{"who" => "Cy"}})

    assert has_element?(view, "#pipeline-preview-as-call[checked]")
    assert has_element?(view, "#pipeline-preview", "Hi Cy")
  end

  test "a parameter declared in the editor gets a field", ctx do
    view = open(ctx, greeter(ctx))
    refute has_element?(view, "#pipeline-preview-param-lang")

    view |> element("#pipeline-parameters-add") |> render_click()

    view
    |> element("#pipeline-parameter-2-name")
    |> render_change(%{
      "_target" => ["parameters", "2", "name"],
      "parameters" => %{"2" => %{"name" => "lang"}}
    })

    assert has_element?(view, "#pipeline-preview-param-lang-value")
  end

  test "a pipeline nothing can call has no Parameters group", ctx do
    view = open(ctx, create_pipeline(ctx, %{implementation: respond("plain")}))

    assert has_element?(view, "#pipeline-preview", "plain")
    refute has_element?(view, "#pipeline-preview-parameters")
    refute has_element?(view, "#pipeline-preview-as-call")
  end
end
