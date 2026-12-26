defmodule Alternera.Pipelines.EngineFeaturesOffTest do
  @moduledoc """
  With the tenant's Pipelines feature off (`Alternera.TenantFeatures`) the
  engine runs no pipeline, and refuses (503 `pipelines_off`) what an access
  check guards; with Tests off the proxy's hook finds no mock.
  """

  # async: false — clears node-wide :pipelines_cache entries.
  use Alternera.DataCase, async: false

  import Alternera.PipelineFactory
  import Alternera.TestHelpers

  alias Alternera.Pipelines
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.ErrorAnswer
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.ProxyHook
  alias AlterneraWeb.FeatureUse
  alias AlterneraWeb.TestsListTabHelpers

  setup do
    tenant = create_tenant()
    Pipelines.Cache.clear(tenant.id, :test)
    on_exit(fn -> Pipelines.Cache.clear(tenant.id, :test) end)
    %{tenant: tenant}
  end

  defp put(tenant, id, on?), do: {:ok, _} = TenantFeatures.put(tenant, id, on?, SystemActor.new())

  defp pipeline(tenant, attrs) do
    pipeline =
      insert_pipeline(
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "p#{System.unique_integer([:positive])}",
            host_pattern: "off.local",
            enabled: true,
            priority: 100,
            conditions: [],
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "backend.local"}
            ]
          },
          attrs
        )
      )

    Pipelines.Cache.clear(tenant.id, :test)
    pipeline
  end

  defp request(path \\ "/orders", host \\ "off.local", auth_info \\ nil) do
    %{
      method: "GET",
      path: path,
      host: host,
      headers: %{"host" => host},
      query_string: "",
      scheme: "http",
      port: 80,
      auth_info: auth_info
    }
  end

  defp refused?(tenant, request) do
    assert {:ok, tracked, []} = Engine.apply_pipelines(request, tenant.id)

    case tracked do
      %{pipeline_result: %{error: %{type: "pipelines_off", status: 503} = error}} ->
        assert ErrorAnswer.status(error) == 503
        true

      _passed ->
        assert tracked.host == request.host
        false
    end
  end

  test "a pipeline changes nothing while off, and runs again when on", %{tenant: tenant} do
    pipeline(tenant, %{})
    assert {:ok, %{host: "backend.local"}, [_]} = Engine.apply_pipelines(request(), tenant.id)

    put(tenant, :pipelines, false)
    assert {:ok, %{host: "off.local"}, []} = Engine.apply_pipelines(request(), tenant.id)
    assert {:unchanged, _, []} = Engine.apply_with_decision(request(), tenant.id)

    put(tenant, :pipelines, true)
    assert {:ok, %{host: "backend.local"}, [_]} = Engine.apply_pipelines(request(), tenant.id)
  end

  test "a request a pipeline's access block guards is refused, signed in or not", ctx do
    pipeline(ctx.tenant, %{
      access_groups: ["partners"],
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/private"}]
    })

    put(ctx.tenant, :pipelines, false)

    assert refused?(ctx.tenant, request("/private/1"))
    partner = %{client_id: Ecto.UUID.generate(), groups: ["partners"], scopes: []}
    assert refused?(ctx.tenant, request("/private/1", "off.local", partner))
    refute refused?(ctx.tenant, request("/public"))
    refute refused?(ctx.tenant, request("/private/1", "elsewhere.local"))
  end

  test "a guard behind a pipeline that ends the flow was never reached; one after Continue was",
       %{tenant: tenant} do
    first = pipeline(tenant, %{priority: 1})
    pipeline(tenant, %{priority: 2, access_groups: ["partners"]})
    continues? = Pipelines.AllowedMethods.continue?(first)

    put(tenant, :pipelines, false)
    assert refused?(tenant, request()) == continues?
  end

  test "a guard with a condition on the body refuses, as it cannot be known", %{tenant: tenant} do
    pipeline(tenant, %{
      access_groups: ["partners"],
      conditions: [
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/b"},
        %{"type" => "request_body", "operator" => "contains", "pattern" => "secret"}
      ]
    })

    put(tenant, :pipelines, false)

    assert refused?(tenant, request("/b"))
    refute refused?(tenant, request("/c"))
  end

  test "a pipeline the body may not match does not hide the guard below it", %{tenant: tenant} do
    pipeline(tenant, %{
      priority: 1,
      conditions: [
        %{"type" => "request_body", "operator" => "contains", "pattern" => "secret"}
      ]
    })

    pipeline(tenant, %{priority: 2, access_groups: ["partners"]})
    put(tenant, :pipelines, false)
    assert refused?(tenant, request())
  end

  test "an API that checks access refuses what it granted, and lets open operations by", ctx do
    {:ok, _} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["off.local"],
          base_path: "/shop",
          access_check: true,
          scope_holders: %{"read" => %{"groups" => ["monitoring"]}},
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{
              "/users" => %{"get" => %{"security" => [%{"oauth" => ["read"]}]}},
              "/status" => %{"get" => %{"security" => []}}
            },
            "components" => %{"securitySchemes" => %{"oauth" => %{"type" => "oauth2"}}}
          }
        },
        actor: SystemActor.new(),
        tenant: ctx.tenant.id
      )

    Pipelines.Cache.clear(ctx.tenant.id, :test)
    put(ctx.tenant, :pipelines, false)

    monitor = %{client_id: Ecto.UUID.generate(), groups: ["monitoring"], scopes: []}
    assert refused?(ctx.tenant, request("/shop/users", "off.local", monitor))
    refute refused?(ctx.tenant, request("/shop/status"))

    # Nobody signed in: the API's own refusal stands.
    assert {:ok, %{pipeline_result: %{error: error}}, []} =
             Engine.apply_pipelines(request("/shop/users"), ctx.tenant.id)

    assert error.type != "pipelines_off"
  end

  test "Tests off: the hook finds no mock, and finds it again", %{tenant: tenant} do
    TestsListTabHelpers.create_test_record(tenant, %{
      conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
    })

    request = Map.put(request(), :tenant_id, tenant.id)
    assert {{:ok, _, _}, _, _} = ProxyHook.find_match_measured(request, tenant.id)

    put(tenant, :tests, false)
    assert {{:error, :no_match}, 0, _} = ProxyHook.find_match_measured(request, tenant.id)
    assert {:head, _, {:error, :no_match}, 0, _} = ProxyHook.decide(request, tenant.id, false)
    assert ProxyHook.execute(request, tenant.id) == {:error, :no_match}
    refute ProxyHook.switched_mocks?(tenant.id)

    refute ProxyHook.mutation?(
             %{"alternera-test-create" => "mock"},
             nil,
             %{tenant_id: tenant.id},
             tenant.id
           )

    put(tenant, :tests, true)
    assert {{:ok, _, _}, _, _} = ProxyHook.find_match_measured(request, tenant.id)
  end

  test "FeatureUse counts what is active", %{tenant: tenant} do
    assert FeatureUse.read(tenant.id, :pipelines) == {:ok, nil}
    pipeline(tenant, %{})
    pipeline(tenant, %{})
    pipeline(tenant, %{enabled: false})

    assert {:ok, %{count: 2, title: "2 active pipelines will stop working"}} =
             FeatureUse.read(tenant.id, :pipelines)

    # Every feature's queries run against the real tables.
    for %{id: id} <- TenantFeatures.all(), do: assert({:ok, _} = FeatureUse.read(tenant.id, id))
  end
end
