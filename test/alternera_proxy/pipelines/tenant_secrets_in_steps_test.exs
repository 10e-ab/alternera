defmodule AlterneraProxy.Pipelines.TenantSecretsInStepsTest do
  @moduledoc """
  A secret reference is text to every step: a step that writes it writes
  the reference, a step that copies it copies the reference, and nothing
  on the exchange says where one went (`Pipelines.WireSecrets` resolves
  it where the request is written to a socket).
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Plugins.Script
  alias AlterneraProxy.Plugins.Transform

  setup do
    tenant = create_tenant()
    create_variable(tenant.id, "ENV", "staging")
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    %{tenant: tenant}
  end

  defp pipeline(tenant, sections) do
    Map.merge(
      %{id: "p", name: "vars", tenant_id: tenant.id},
      Runner.prepare(sections, %{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "vars"})
    )
  end

  defp request(tenant),
    do: %{
      method: "GET",
      url: "http://api.example.com/x",
      path: "/x",
      query_string: "",
      host: "api.example.com",
      headers: %{},
      tenant_id: tenant.id
    }

  defp step(plugin, settings), do: %{"plugin" => plugin, "settings" => settings}
  defp headers(set), do: step("rewrite", %{"rewrites" => [%{"type" => "headers", "set" => set}]})

  test "a rewrite writes the reference, plain references resolved, and tracks nothing", %{
    tenant: tenant
  } do
    p =
      pipeline(tenant, %{
        on_receive: [headers(%{"Authorization" => "Bearer {{secret.TOKEN}} {{ENV}}"})]
      })

    %Result{exchange: exchange, message: message} = Runner.run_request(p, request(tenant))

    assert message.headers["Authorization"] == "Bearer {{secret.TOKEN}} staging"
    refute Map.has_key?(exchange, :sensitive)
    refute Map.has_key?(message.pipeline_state, :sensitive)
    refute inspect(exchange, limit: :infinity, printable_limit: :infinity) =~ "s3cr3t"
  end

  test "a transform copying a header a secret went into copies the reference", %{
    tenant: tenant
  } do
    p =
      pipeline(tenant, %{
        on_receive: [
          headers(%{"Authorization" => "Bearer {{secret.TOKEN}}"}),
          step("transform", %{
            "source" => %{"in" => "request_headers", "name" => "Authorization"},
            "target" => %{"in" => "request_headers", "name" => "X-Copy"},
            "actions" => [%{"action" => "append", "value" => "!"}]
          })
        ]
      })

    %Result{status: :cont, message: message} = Runner.run_request(p, request(tenant))
    assert message.headers["X-Copy"] == "Bearer {{secret.TOKEN}}!"
  end

  test "an On send transform may hold a secret reference for a step that sends it", %{
    tenant: tenant
  } do
    assert Transform.templates(%{
             "direction" => "response",
             "actions" => [%{"action" => "replace", "value" => "{{secret.TOKEN}}"}]
           }) == [{"{{secret.TOKEN}}", :secret}]

    assert Script.templates(%{
             "direction" => "response",
             "source" => ~s|return tenant.secret("TOKEN")|
           }) == [{"{{secret.TOKEN}}", :secret}]

    p =
      pipeline(tenant, %{
        on_send: [
          step("script", %{
            "source" => ~s|return "k=" .. tenant.secret("TOKEN")|,
            "target" => %{"in" => "vars", "name" => "payload"}
          })
        ]
      })

    response = %{status: 200, headers: %{}, body: ""}

    %Result{status: :cont, exchange: exchange} =
      Runner.run_response([p], response, Runner.exchange(request(tenant)))

    assert exchange.vars["payload"] == "k={{secret.TOKEN}}"
  end

  test "a Respond that reads a variable holding a reference answers the reference", %{
    tenant: tenant
  } do
    p =
      pipeline(tenant, %{
        on_receive: [
          step("transform", %{
            "source" => %{"in" => "request_headers", "name" => "X-In"},
            "target" => %{"in" => "vars", "name" => "tok"},
            "actions" => [%{"action" => "replace", "value" => "{{secret.TOKEN}}"}]
          }),
          step("respond", %{"status" => 200, "body" => "got ${var.tok}"})
        ]
      })

    %Result{status: :respond, answer: answer} =
      Runner.run_request(p, Map.put(request(tenant), :headers, %{"X-In" => "x"}))

    assert answer.body == "got {{secret.TOKEN}}"
  end
end
