defmodule Alternera.Pipelines.EngineApiAccessTest do
  @moduledoc """
  An API that checks access (`ApiDefinition.access_check`) decides every
  request to it before any pipeline runs (`Pipelines.Engine`,
  `ApiDefinitions.Access`): a refusal stops the request with no pipeline
  run, at a host no pipeline names as well, and a pass lets a matched
  pipeline run with its own access block stepping aside.
  """

  # async: false — clears node-wide :pipelines_cache entries.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers
  import Alternera.PipelineFactory
  import Alternera.ReverseProxyTestHelpers

  alias Alternera.Pipelines
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions.AccessTable
  alias Alternera.Testing.Environment

  @monitor "6f1c3c1e-0000-4000-8000-000000000001"

  setup do
    tenant = create_tenant(%{name: "API access #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "api-access-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["shop.local", "bare.local"],
          base_path: "/shop",
          access_check: true,
          scope_holders: %{"health:read" => %{"groups" => ["monitoring"]}},
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{
              "/health" => %{"get" => %{"security" => [%{"oauth" => ["health:read"]}]}},
              "/users" => %{"get" => %{"security" => [%{"oauth" => ["users:read"]}]}},
              "/status" => %{"get" => %{"security" => []}}
            },
            "components" => %{"securitySchemes" => %{"oauth" => %{"type" => "oauth2"}}}
          }
        },
        actor: user,
        tenant: tenant.id
      )

    # Its own block names a group the monitor is not in: under the API it
    # steps aside.
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "shop",
      host_pattern: "shop.local",
      enabled: true,
      priority: 100,
      conditions: [],
      access_groups: ["partners"]
    })

    Pipelines.Cache.clear(tenant.id, :test)
    on_exit(fn -> Pipelines.Cache.clear(tenant.id, :test) end)

    {:ok, tenant: tenant, definition: definition, user: user}
  end

  defp request(host, method, path, auth_info \\ nil) do
    %{
      method: method,
      path: path,
      host: host,
      headers: %{"host" => host},
      query_string: "",
      scheme: "http",
      port: 80,
      auth_info: auth_info
    }
  end

  defp monitor, do: %{client_id: @monitor, groups: ["monitoring"], scopes: []}

  defp refusal(tenant, request) do
    assert {:ok, tracked, []} = Pipelines.Engine.apply_pipelines(request, tenant.id)
    assert tracked.pipeline_evaluation_mode == :api_access
    tracked.pipeline_result.error
  end

  test "the monitor reaches health, and the pipeline's own block steps aside", %{tenant: tenant} do
    assert {:ok, tracked, [applied]} =
             Pipelines.Engine.apply_pipelines(
               request("shop.local", "GET", "/shop/health", monitor()),
               tenant.id
             )

    assert tracked.api_access
    refute get_in(applied, [:result, :refused])
  end

  test "the grant is for the call as it arrived, not where a step sends it", %{tenant: tenant} do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "rewrites",
      host_pattern: "shop.local",
      enabled: true,
      priority: 10,
      conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/shop/health"}],
      before: [
        %{
          "id" => "to-users",
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [%{"type" => "path", "action" => "rewrite", "value" => "/shop/users"}]
          }
        }
      ],
      implementation: [%{"id" => "go", "type" => "continue"}]
    })

    Pipelines.Cache.clear(tenant.id, :test)

    assert {:ok, tracked, [_rewrites, shop]} =
             Pipelines.Engine.apply_pipelines(
               request("shop.local", "GET", "/shop/health", monitor()),
               tenant.id
             )

    assert shop.result.refused
    assert tracked.pipeline_result.error.status == 403
  end

  test "a client's groups are read for it when the request does not carry them", ctx do
    client =
      create_client(ctx.tenant, %{display_name: "Uptime", groups: ["monitoring"]})

    auth_info = %{client_id: to_string(client.id), method: :api_key}

    assert {:ok, tracked, [_applied]} =
             Pipelines.Engine.apply_pipelines(
               request("shop.local", "GET", "/shop/health", auth_info),
               ctx.tenant.id
             )

    assert tracked.api_access
  end

  test "a tenant id that is no UUID has no APIs to check, even one 16 bytes long" do
    # 16 bytes is what `Ecto.UUID.cast/1` takes for a raw UUID.
    assert AccessTable.entries("h1pf-drop-599714", :live) == {:ok, []}
    assert AccessTable.entries("not-a-tenant", :live) == {:ok, []}
    assert AccessTable.entries(nil, :live) == {:ok, []}
  end

  describe "coverage of a pipeline under the API" do
    @health %{
      host_pattern: "shop.local",
      conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/shop/health"}]
    }

    test "a pipeline every request of which the API grants by a scope is covered whole", ctx do
      assert {:all, %{decides?: true, live?: true, documented?: true}} =
               AccessTable.coverage(ctx.tenant.id, @health)
    end

    test "not while an environment with its own releases serves the API without the check",
         ctx do
      environment =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "Staging"}, tenant: ctx.tenant.id)
        |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

      # Before any release there it serves Live's: covered.
      assert {:all, %{live?: true}} = AccessTable.coverage(ctx.tenant.id, @health)

      # Its release pinned a revision of the API from before the check: its
      # table, stored as a read stores it, under a standing claim.
      served = {:environment, to_string(environment.id)}
      claim = make_ref()
      :ets.insert(:pipelines_cache, {{ctx.tenant.id, :api_access, {:claim, served}}, claim})
      :ets.insert(:pipelines_cache, {{ctx.tenant.id, :api_access, served}, {claim, []}})

      assert {:all, %{live?: false}} = AccessTable.coverage(ctx.tenant.id, @health)
    end
  end

  test "the monitor is refused the rest of the API, 403", %{tenant: tenant} do
    error = refusal(tenant, request("shop.local", "GET", "/shop/users", monitor()))
    assert error.type == "forbidden" and error.status == 403
  end

  test "no client is 401, an undocumented path 403", %{tenant: tenant} do
    # With the challenge a site's own 401 sends (no site here: the default).
    assert %{type: "unauthenticated", status: 401, challenge: ~s(Bearer realm="api")} =
             refusal(tenant, request("shop.local", "GET", "/shop/health"))

    assert %{type: "forbidden", status: 403} =
             refusal(tenant, request("shop.local", "GET", "/shop/orders", monitor()))
  end

  test "a host no pipeline names is checked too", %{tenant: tenant} do
    assert %{type: "forbidden"} =
             refusal(tenant, request("bare.local", "GET", "/shop/users", monitor()))
  end

  test "outside the base path the pipeline's own block decides", %{tenant: tenant} do
    assert {:ok, tracked, [applied]} =
             Pipelines.Engine.apply_pipelines(
               request("shop.local", "GET", "/other", monitor()),
               tenant.id
             )

    refute Map.has_key?(tracked, :api_access)
    assert applied.result.refused
  end

  test "an api_access the request arrives with is dropped, not trusted", %{tenant: tenant} do
    forged = Map.put(request("shop.local", "GET", "/other", monitor()), :api_access, "forged")

    assert {:ok, tracked, [applied]} = Pipelines.Engine.apply_pipelines(forged, tenant.id)

    refute Map.has_key?(tracked, :api_access)
    assert applied.result.refused
  end

  test "a trigger's run drops a forged api_access too", %{tenant: tenant} do
    {:ok, candidates} = Pipelines.Releases.candidate_pipelines(tenant.id)
    forged = Map.put(request("shop.local", "GET", "/other", monitor()), :api_access, "forged")

    assert {:ok, tracked, [applied]} =
             Pipelines.Engine.apply_pipelines(forged, tenant.id, candidate_pipelines: candidates)

    refute Map.has_key?(tracked, :api_access)
    assert applied.result.refused
  end

  test "an open operation passes the API, and the pipeline's own block still decides",
       %{tenant: tenant} do
    assert {:ok, tracked, [applied]} =
             Pipelines.Engine.apply_pipelines(
               request("shop.local", "GET", "/shop/status", monitor()),
               tenant.id
             )

    refute Map.has_key?(tracked, :api_access)
    assert applied.result.refused
  end

  test "a save takes effect on the next request, the table read before it dropped", ctx do
    assert {:ok, %{api_access: _}, _applied} =
             Pipelines.Engine.apply_pipelines(
               request("shop.local", "GET", "/shop/health", monitor()),
               ctx.tenant.id
             )

    {:ok, _} =
      ApiDefinition.update(ctx.definition, %{scope_holders: %{}},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    assert %{type: "forbidden"} =
             refusal(ctx.tenant, request("shop.local", "GET", "/shop/health", monitor()))
  end

  describe "an API on a reverse site" do
    setup ctx do
      n = System.unique_integer([:positive])
      old = "api-#{n}.shop.test"
      site = create_reverse_site!(ctx.tenant, hostname: old, upstream_port: 9)

      {:ok, on_site} =
        ApiDefinition.create(
          %{
            tenant_id: ctx.tenant.id,
            name: "Users",
            namespace: "users",
            reverse_site_id: site.id,
            access_check: true,
            scope_holders: %{"users:admin" => %{"groups" => ["admins"]}},
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "Users", "version" => "1"},
              "paths" => %{
                "/users/{id}" => %{"delete" => %{"security" => [%{"oauth" => ["users:admin"]}]}}
              },
              "components" => %{"securitySchemes" => %{"oauth" => %{"type" => "oauth2"}}}
            }
          },
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      {:ok, site: site, on_site: on_site, old: old, new: "api2-#{n}.shop.test"}
    end

    defp save_site!(site, attrs, ctx) do
      site
      |> Ash.Changeset.for_update(:update, attrs, actor: ctx.user, tenant: ctx.tenant.id)
      |> Ash.update!()
    end

    # The door serves a hostname the moment the site is saved with it, so
    # the API must check it from that moment too: the table holds the
    # site's hostnames as they were when it was built.
    test "a hostname added to the site is checked on the next request", ctx do
      assert %{status: 401} = refusal(ctx.tenant, request(ctx.old, "DELETE", "/users/7"))

      save_site!(ctx.site, %{hostnames: [ctx.old, ctx.new]}, ctx)

      assert %{status: 401} = refusal(ctx.tenant, request(ctx.new, "DELETE", "/users/7"))
      assert %{status: 401} = refusal(ctx.tenant, request(ctx.old, "DELETE", "/users/7"))
    end

    test "a site moved to another hostname is checked there, and no longer at the old one",
         ctx do
      assert %{status: 401} = refusal(ctx.tenant, request(ctx.old, "DELETE", "/users/7"))

      save_site!(ctx.site, %{hostnames: [ctx.new]}, ctx)

      assert %{status: 401} = refusal(ctx.tenant, request(ctx.new, "DELETE", "/users/7"))

      assert {:ok, tracked, []} =
               Pipelines.Engine.apply_pipelines(
                 request(ctx.old, "DELETE", "/users/7"),
                 ctx.tenant.id
               )

      refute tracked.pipeline_evaluation_mode == :api_access
    end

    test "a deleted site's hostnames are the API's no longer", ctx do
      assert %{status: 401} = refusal(ctx.tenant, request(ctx.old, "DELETE", "/users/7"))

      Ash.destroy!(ctx.site, actor: ctx.user, tenant: ctx.tenant.id)

      assert {:ok, entries} = AccessTable.entries(ctx.tenant.id, :live)
      assert %{hosts: []} = Enum.find(entries, &(&1.name == "Users"))
    end
  end

  test "a clear takes a read's claim with the table, so a read across it keeps nothing", ctx do
    assert {:ok, [_entry]} = AccessTable.entries(ctx.tenant.id, :saved)
    claim_key = {ctx.tenant.id, :api_access, {:claim, :saved}}
    assert [{^claim_key, _claim}] = :ets.lookup(:pipelines_cache, claim_key)

    Pipelines.Cache.clear(ctx.tenant.id, :test)

    assert :ets.lookup(:pipelines_cache, claim_key) == []
    assert :ets.lookup(:pipelines_cache, {ctx.tenant.id, :api_access, :saved}) == []
  end

  test "a table stored after a clear took its claim never counts", ctx do
    served = :saved
    stale = make_ref()

    # A read claimed, a clear came in, the read stored late.
    :ets.insert(:pipelines_cache, {{ctx.tenant.id, :api_access, {:claim, served}}, stale})
    Pipelines.Cache.clear(ctx.tenant.id, :test)
    :ets.insert(:pipelines_cache, {{ctx.tenant.id, :api_access, served}, {stale, []}})

    # The stale empty table would let everything through; it is read again.
    assert {:ok, [%{name: "Shop"}]} = AccessTable.entries(ctx.tenant.id, served)
  end

  describe "reads that overlap" do
    # A process that calls `paused_read/2` stops once its query has answered,
    # before it stores the table, until it is sent `:store`.
    setup do
      test = self()
      handler = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler,
        [:alternera, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if query =~ "api_definitions" do
            send(test, {:queried, self()})

            if Process.delete(:pause_read) do
              send(test, {:paused, self()})

              receive do
                :store -> :ok
              after
                10_000 -> raise "never told to store"
              end
            end
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    defp paused_read(tenant_id, served) do
      task =
        Task.async(fn ->
          Process.put(:pause_read, true)
          AccessTable.entries(tenant_id, served)
        end)

      pid = task.pid
      assert_receive {:paused, ^pid}, 5_000
      task
    end

    defp store(task) do
      send(task.pid, :store)
      Task.await(task)
    end

    # Each read used to put its own claim over the one standing: the table of
    # the read that stored last then never counted, and under load every
    # request read the database.
    test "store under one claim, so the next lookup reads no database", ctx do
      first = paused_read(ctx.tenant.id, :saved)
      second = paused_read(ctx.tenant.id, :saved)

      # The first to start stores while the second is still reading.
      assert {:ok, [%{name: "Shop"}]} = store(first)
      reader = self()
      flush_queried()
      assert {:ok, [%{name: "Shop"}]} = AccessTable.entries(ctx.tenant.id, :saved)
      refute_received {:queried, ^reader}

      assert {:ok, [%{name: "Shop"}]} = store(second)
      flush_queried()
      assert {:ok, [%{name: "Shop"}]} = AccessTable.entries(ctx.tenant.id, :saved)
      refute_received {:queried, ^reader}
    end

    test "never bring back what a save during them replaced", ctx do
      first = paused_read(ctx.tenant.id, :saved)
      second = paused_read(ctx.tenant.id, :saved)

      {:ok, _} =
        ApiDefinition.update(ctx.definition, %{name: "Shop renamed"},
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      # Read before the save, stored after it, with no newer read under way...
      assert {:ok, [%{name: "Shop"}]} = store(first)
      assert {:ok, [%{name: "Shop renamed"}]} = AccessTable.entries(ctx.tenant.id, :saved)

      # ... and over the newer table.
      assert {:ok, [%{name: "Shop"}]} = store(second)
      assert {:ok, [%{name: "Shop renamed"}]} = AccessTable.entries(ctx.tenant.id, :saved)
    end

    defp flush_queried do
      receive do
        {:queried, _pid} -> flush_queried()
      after
        0 -> :ok
      end
    end
  end

  test "switched off, nothing is checked", ctx do
    {:ok, _} =
      ApiDefinition.update(ctx.definition, %{access_check: false},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    assert {:ok, tracked, []} =
             Pipelines.Engine.apply_pipelines(
               request("bare.local", "GET", "/shop/users"),
               ctx.tenant.id
             )

    assert tracked.pipeline_evaluation_mode == :no_host_pipelines
  end

  test "a pinned revision carries its access, as a release reads it", ctx do
    alias Alternera.Pipelines.ApiDefinitions

    pinned = ctx.definition.revision

    {:ok, later} =
      ApiDefinition.update(ctx.definition, %{access_check: false},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    assert later.revision == pinned + 1

    assert {:ok, %{"access_check" => true, "scope_holders" => holders}} =
             ApiDefinitions.revision_snapshot(ctx.tenant.id, ctx.definition.id, pinned)

    assert holders["health:read"]["groups"] == ["monitoring"]
  end
end
