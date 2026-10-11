defmodule ReactiveProxy.Pipelines.TenantVariablesSurfacesTest do
  @moduledoc """
  What the proxy shows about a pipeline run never carries a secret a step
  sent: the execution record (its transformed URL and the variables the
  steps left) and the match tester show the reference instead; a plain
  variable in a pipeline's match condition is compared as its value.
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TenantVarFixtures

  alias ReactiveProxy.Pipelines.Engine
  alias ReactiveProxy.Pipelines.MatchTest
  alias ReactiveProxy.Pipelines.Pipeline

  setup do
    tenant = ReactiveProxy.TestHelpers.create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    create_variable(tenant.id, "ENV", "staging")

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "secrets",
      host_pattern: "shop.example.test",
      priority: 10,
      enabled: true,
      conditions: [
        %{"type" => "header", "name" => "x-env", "operator" => "equals", "value" => "{{ENV}}"}
      ],
      on_receive: [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [
              %{"type" => "headers", "set" => %{"Authorization" => "Bearer {{secret.TOKEN}}"}},
              %{"type" => "query", "add" => %{"key" => "{{secret.TOKEN}}"}}
            ]
          }
        },
        %{
          "plugin" => "script",
          "settings" => %{
            "source" => ~s|return tenant.secret("TOKEN")|,
            "target" => %{"in" => "vars", "name" => "tok"}
          }
        }
      ]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant}
  end

  test "the match tester shows references, never the value", %{tenant: tenant} do
    assert {:ok, result} =
             MatchTest.run(tenant.id, %{
               method: "GET",
               url: "https://shop.example.test/cart",
               headers: %{"x-env" => "staging"}
             })

    serialized = inspect(result, limit: :infinity, printable_limit: :infinity)
    refute serialized =~ "s3cr3t"
    assert result.transformed.headers["Authorization"] == "Bearer {{secret.TOKEN}}"
    assert serialized =~ "{{secret.TOKEN}}"
  end

  test "a match condition holding {{ENV}} compares the variable's value", %{tenant: tenant} do
    assert {:ok, %{pipelines: []}} =
             MatchTest.run(tenant.id, %{
               method: "GET",
               url: "https://shop.example.test/cart",
               headers: %{"x-env" => "production"}
             })
  end

  test "the execution record shows the transformed URL and the variables masked",
       %{tenant: tenant} do
    request = %{
      method: "GET",
      url: "https://shop.example.test/cart",
      scheme: "https",
      host: "shop.example.test",
      port: 443,
      path: "/cart",
      query_string: "",
      headers: %{"x-env" => "staging"},
      tenant_id: tenant.id,
      client_ip: "127.0.0.1"
    }

    {:ok, transformed, [applied]} = Engine.apply_pipelines(request, tenant.id)

    # The request keeps the reference: the value goes in at the socket
    # (`Pipelines.WireSecrets`), never into the exchange.
    assert transformed.headers["Authorization"] == "Bearer {{secret.TOKEN}}"
    refute inspect(transformed, limit: :infinity, printable_limit: :infinity) =~ "s3cr3t"

    data = applied.execution_data
    refute inspect(data, limit: :infinity, printable_limit: :infinity) =~ "s3cr3t"
    assert URI.decode_www_form(data.transformed_url) =~ "key={{secret.TOKEN}}"

    script = Enum.find(data.summary.steps, &(&1.plugin == "script"))
    assert script.vars["tok"] == "{{secret.TOKEN}}"
  end
end
