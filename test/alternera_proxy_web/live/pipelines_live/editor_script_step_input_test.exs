defmodule AlterneraProxyWeb.PipelinesLive.EditorScriptStepInputTest do
  @moduledoc """
  A Script step's starter (`Plugins.Script.Starter`) is built from the
  step's input: the linked exchange's body on the step's side as the
  earlier enabled body steps on that side leave it
  (`Pipelines.Preview.step_input/4`). A disabled step and a step on the
  other side do not count.
  """

  # async: false — the step input runs the body phase only with body
  # transformations on, read from the application-wide settings cache. An
  # async test gets a cache instance of its own, which the LiveView process
  # does not see.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange

  @request_body ~s({"qty": 1, "customer": {"name": "x"}, "lines": [{"sku": "a", "n": 2}]})

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Script Input Tenant #{System.unique_integer([:positive])}"})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://script.example.com/orders",
        status_code: 200,
        request_headers: %{"content-type" => "application/json"},
        response_headers: %{"content-type" => "application/json"},
        request_text_body: @request_body,
        request_content_type: "application/json",
        response_text_body: ~s({"ok": true}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    admin = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, exchange: exchange}
  end

  defp pipeline(tenant, exchange, steps) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Script Input #{System.unique_integer([:positive])}",
          host_pattern: "script.example.com",
          priority: 50,
          source_exchange_id: exchange.id
        }
        |> Map.merge(PipelineFactory.sections_from(steps))
        |> PipelineFactory.to_flow(),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    # The settings cache entry is what the step input reads; write it last.
    update_tenant_and_sync(tenant, %{body_transformations_enabled: true})
    pipeline
  end

  defp map_step(direction, fields, enabled \\ true) do
    %{
      "plugin" => "map",
      "enabled" => enabled,
      "settings" => %{"direction" => direction, "fields" => fields}
    }
  end

  @rename [%{"to" => "count", "from" => "qty"}, %{"to" => "buyer", "from" => "customer"}]

  defp add_script(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_script_to(view, :request)
    view
  end

  # `:request` appends the step to Before, `:response` to After.
  defp add_script_to(view, side) do
    list = section(side)

    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => "script"}})
  end

  defp section(:request), do: "before"
  defp section(:response), do: "after"

  defp source(view, side \\ :request, index) do
    view
    |> element("#pipeline-step-#{section(side)}-#{index}-source")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
  end

  @renamed """
  local input = json.decode(req.body)
  local buyer = input.buyer or {}

  local output = obj(
    "count", input.count,
    "buyer", obj(
      "name", buyer.name
    )
  )

  return json.encode(output, { omit_nulls = "none", omit_empty = false })
  """

  test "the starter follows the body as the earlier steps on its side leave it", ctx do
    pipeline =
      pipeline(ctx.tenant, ctx.exchange, [
        map_step("request", @rename),
        # Not run: disabled.
        map_step("request", [%{"to" => "zzz", "from" => "count"}], false),
        # The other side.
        map_step("response", [%{"to" => "other", "from" => "ok"}])
      ])

    # The two request steps sit in Before, the response one in After; the
    # new step goes at Before's end, at index 2.
    view = add_script(ctx.conn, pipeline)
    assert source(view, 2) == @renamed
    # Key names only: no value of the body is in the script.
    refute source(view, 2) =~ "\"x\""
  end

  test "Generate builds from the step input at the step's position", ctx do
    pipeline = pipeline(ctx.tenant, ctx.exchange, [map_step("request", @rename)])
    view = add_script(ctx.conn, pipeline)

    name = "pipeline-step-before-1-source"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => "return 1\n"})

    view |> element("#pipeline-step-before-1-generate") |> render_click()
    assert source(view, 1) == @renamed

    # A step in After, which no earlier step changes: the recorded body.
    add_script_to(view, :response)

    assert source(view, :response, 0) ==
             "local input = json.decode(res.body)\n\nlocal output = obj(\n  \"ok\", input.ok\n)\n" <>
               "\nreturn json.encode(output, { omit_nulls = \"none\", omit_empty = false })\n"
  end

  test "a disabled earlier step does not change the starter", ctx do
    pipeline = pipeline(ctx.tenant, ctx.exchange, [map_step("request", @rename, false)])
    view = add_script(ctx.conn, pipeline)

    assert source(view, 1) =~ ~s("qty", input.qty)
    assert source(view, 1) =~ ~s("customer", obj()
  end

  test "Generate on an XML step input gives the XML starter", ctx do
    xml = ~s(<order id="7"><item>2</item><total>5</total></order>)

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        method: "POST",
        url: "https://script.example.com/orders",
        status_code: 200,
        request_headers: %{"content-type" => "application/xml"},
        response_headers: %{"content-type" => "application/xml"},
        request_text_body: xml,
        request_content_type: "application/xml",
        response_text_body: xml,
        response_content_type: "application/xml",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    view = add_script(ctx.conn, pipeline(ctx.tenant, exchange, []))

    starter = """
    local input = xml.decode(req.body)
    local item = xml.find(input, "item")
    local total = xml.find(input, "total")

    local output = xml.element("order", obj("id", xml.attr(input, "id")), {
      item and xml.element("item", nil, { xml.text(item) }),
      total and xml.element("total", nil, { xml.text(total) })
    })

    return xml.encode(output)
    """

    assert source(view, 0) == starter

    name = "pipeline-step-before-0-source"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => "return 1\n"})
    view |> element("#pipeline-step-before-0-generate") |> render_click()
    assert source(view, 0) == starter
  end

  defp type_source(view, source) do
    name = "pipeline-step-before-0-source"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => source})
  end

  defp request_body(view),
    do: view |> element("#pipeline-preview-body-request") |> render()

  test "removing or emptying head and tail updates the preview", ctx do
    view = add_script(ctx.conn, pipeline(ctx.tenant, ctx.exchange, []))
    view |> element("#pipeline-step-before-0-mode-stream") |> render_click()

    with_hooks = ~s|stream { from = "$.lines" }
function head(h) return obj("headed", true) end
function each(r) return r end
function tail(t) return obj("tailed", true) end
|

    type_source(view, with_hooks)
    assert request_body(view) =~ "headed"
    assert request_body(view) =~ "tailed"

    type_source(view, ~s|stream { from = "$.lines" }
function head(h) end
function each(r) return r end
function tail(t) end
|)

    refute request_body(view) =~ "headed"
    refute request_body(view) =~ "tailed"

    type_source(view, with_hooks)
    assert request_body(view) =~ "headed"

    type_source(view, ~s|stream { from = "$.lines" }\nfunction each(r) return r end\n|)
    refute request_body(view) =~ "headed"
    refute request_body(view) =~ "tailed"
  end
end
