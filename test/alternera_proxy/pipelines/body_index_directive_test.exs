defmodule AlterneraProxy.Pipelines.BodyIndexDirectiveTest do
  @moduledoc """
  A Configuration step's `request_body_index` and `response_body_index`
  reach the exchange's directives through the plugin boundary
  (`Plugin.CallAdapter.directive_keys/0`), as the runner reads them for
  the body's JSON index (`Runner.json_index/1`).
  """
  # async: false — the licence override is global.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Runner

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    {:ok, tenant: create_tenant()}
  end

  test "a Configuration step's body index keys become the exchange's directives", ctx do
    id = "index"

    step = %{
      "id" => "index",
      "plugin" => "configuration",
      "settings" => %{"request_body_index" => "always", "response_body_index" => "off"}
    }

    pipeline =
      %{id: id, name: id, tenant_id: ctx.tenant.id, priority: 100}
      |> Map.merge(
        Runner.prepare(%{on_receive: [step], continue: false}, %{
          tenant_id: ctx.tenant.id,
          pipeline_id: id,
          pipeline_name: id
        })
      )

    request = %{
      method: "GET",
      host: "h",
      url: "http://h/orders",
      path: "/orders",
      headers: %{},
      id: "exch-1",
      tenant_id: ctx.tenant.id
    }

    {request, _one, _continue?} = Runner.cascade_step(pipeline, request)

    assert get_in(request, [:pipeline_state, :directives]) ==
             %{request_body_index: :always, response_body_index: :off}
  end
end
