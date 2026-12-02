defmodule Alternera.Pipelines.EnvironmentStoresTest do
  @moduledoc """
  Each environment has stores of its own (`Store.Scope.environment/2`): a
  request in an environment reads and writes its environment's entries,
  local and persistent alike, with the tenant's store settings; the
  default environment keeps the tenant's own key. Deleting an environment
  drops its stores, and deleting the tenant drops every environment's.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Licensing
  alias Alternera.Mcp.StoreTools
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Persistent
  alias Alternera.Pipelines.Store.ReadCache
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Plugins.Throttle.Gate
  alias Alternera.Repo
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment

  @ref {:named, "kept"}

  setup do
    tenant = TestHelpers.create_tenant()

    %{
      tenant: tenant.id,
      qa: environment(tenant.id, "QA"),
      staging: environment(tenant.id, "Staging")
    }
  end

  defp environment(tenant, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{tenant_id: tenant, name: name})
    |> Ash.create!(authorize?: false, tenant: tenant)
  end

  defp limits, do: Limits.new(%{})

  defp run_steps(tenant, steps, environment_id, extra \\ %{}) do
    pipeline =
      Map.merge(
        %{id: "p", name: "p", tenant_id: tenant},
        Runner.prepare(%{on_receive: steps}, %{tenant_id: tenant, pipeline_id: "p"})
      )

    request =
      Map.merge(
        %{
          method: "GET",
          host: "h",
          url: "http://h/",
          path: "/",
          headers: %{},
          tenant_id: tenant,
          auth_info: %{environment_id: environment_id}
        },
        extra
      )

    {result, _log} = ExUnit.CaptureLog.with_log(fn -> Runner.run_request(pipeline, request) end)
    result
  end

  defp increment,
    do: %{
      "id" => "s",
      "plugin" => "store",
      "settings" => %{
        "store" => "kept",
        "operation" => "update",
        "key" => "hits",
        "mode" => "increment",
        "by" => 1,
        "create_if_missing" => true
      }
    }

  defp rows(tenant) do
    %{rows: rows} =
      Repo.query!(
        "SELECT environment_id, value_bytes FROM pipeline_store_entries WHERE tenant_id = $1",
        [Ecto.UUID.dump!(tenant)]
      )

    rows
  end

  describe "the environment's store key" do
    test "names its tenant and environment, and the default is the tenant's own" do
      tenant = Ecto.UUID.generate()
      environment = Ecto.UUID.generate()
      key = Scope.environment(tenant, environment)

      assert Scope.environment(tenant, nil) == tenant
      assert Scope.split(key) == {tenant, environment}
      assert Scope.split(tenant) == {tenant, nil}
      assert Scope.config_tenant(key) == tenant
      assert Scope.environment_id(key) == environment
      refute Scope.scoped?(key)
      assert Scope.created_ms(key) == nil
    end

    test "a test run's scope still names its tenant" do
      tenant = Ecto.UUID.generate()
      assert Scope.config_tenant(Scope.new(tenant)) == tenant
    end
  end

  describe "a Store step in an environment" do
    test "counts in its environment's store, apart from the default's and another's",
         %{tenant: tenant, qa: qa, staging: staging} do
      for _ <- 1..3, do: assert(run_steps(tenant, [increment()], qa.id).status == :cont)
      assert run_steps(tenant, [increment()], staging.id).status == :cont

      assert {:ok, 3, _meta} = Store.get(Scope.environment(tenant, qa.id), @ref, "hits")
      assert {:ok, 1, _meta} = Store.get(Scope.environment(tenant, staging.id), @ref, "hits")
      assert :miss = Store.get(tenant, @ref, "hits")

      assert run_steps(tenant, [increment()], nil).status == :cont
      assert {:ok, 1, _meta} = Store.get(tenant, @ref, "hits")
    end

    test "a dry run in an environment writes nothing", %{tenant: tenant, qa: qa} do
      assert run_steps(tenant, [increment()], qa.id, %{pipeline_dry_run: true}).status == :cont
      assert :miss = Store.get(Scope.environment(tenant, qa.id), @ref, "hits")
    end

    test "a persistent store keeps each environment's rows apart, with the tenant's settings",
         %{tenant: tenant, qa: qa} do
      features = Application.get_env(:alternera, :features, %{})
      Licensing.put_test_override(:features, Map.put(features, :persistent_store, true))

      {:ok, _config} =
        StoreConfig.create(
          %{tenant_id: tenant, name: "kept", kind: :persistent, read_cache_ms: 0},
          authorize?: false,
          tenant: tenant
        )

      assert run_steps(tenant, [increment()], qa.id).status == :cont
      assert run_steps(tenant, [increment()], qa.id).status == :cont
      assert run_steps(tenant, [increment()], nil).status == :cont

      environments = tenant |> rows() |> Enum.map(fn [id, _bytes] -> Ecto.UUID.load!(id) end)
      assert Enum.sort(environments) == Enum.sort([qa.id, "00000000-0000-0000-0000-000000000000"])

      assert {:ok, 2, _meta} = Store.get(Scope.environment(tenant, qa.id), @ref, "hits")
      assert {:ok, 1, _meta} = Store.get(tenant, @ref, "hits")
    end

    test "the sweep deletes the rows of an environment that no longer exists",
         %{tenant: tenant, qa: qa} do
      features = Application.get_env(:alternera, :features, %{})
      Licensing.put_test_override(:features, Map.put(features, :persistent_store, true))

      {:ok, _config} =
        StoreConfig.create(
          %{tenant_id: tenant, name: "kept", kind: :persistent, read_cache_ms: 0},
          authorize?: false,
          tenant: tenant
        )

      # A row written after its environment's destroy: one that never existed.
      gone = Scope.environment(tenant, Ecto.UUID.generate())
      :ok = Store.put(gone, @ref, "k", "late", limits: limits())
      :ok = Store.put(Scope.environment(tenant, qa.id), @ref, "k", "qa", limits: limits())
      :ok = Store.put(tenant, @ref, "k", "live", limits: limits())
      assert length(rows(tenant)) == 3

      assert {:ok, count} = Persistent.sweep_deleted_environments()
      assert count >= 1
      assert :miss = Store.get(gone, @ref, "k")
      assert {:ok, "qa", _meta} = Store.get(Scope.environment(tenant, qa.id), @ref, "k")
      assert {:ok, "live", _meta} = Store.get(tenant, @ref, "k")
    end
  end

  describe "a Throttle step in an environment" do
    test "takes its turn from its environment's gate", %{tenant: tenant, qa: qa, staging: staging} do
      name = "env-#{System.unique_integer([:positive])}"

      throttle = %{
        "id" => "t",
        "plugin" => "throttle",
        "settings" => %{"name" => name, "max_concurrent" => 1, "max_wait_ms" => 0}
      }

      # Each holds its turn to the end of the exchange; one gate would
      # refuse the second.
      assert run_steps(tenant, [throttle], qa.id).status == :cont
      assert run_steps(tenant, [throttle], staging.id).status == :cont

      environments =
        Gate.list(tenant)
        |> Enum.filter(&(&1.name == name))
        |> Enum.map(& &1.environment_id)

      assert Enum.sort(environments) == Enum.sort([qa.id, staging.id])
    end
  end

  describe "deleting" do
    test "an environment drops its stores and leaves the others",
         %{tenant: tenant, qa: qa, staging: staging} do
      qa_key = Scope.environment(tenant, qa.id)
      staging_key = Scope.environment(tenant, staging.id)
      :ok = Store.put(qa_key, @ref, "k", "qa", limits: limits())
      :ok = Store.put(staging_key, @ref, "k", "staging", limits: limits())
      :ok = Store.put(tenant, @ref, "k", "live", limits: limits())

      ExUnit.CaptureLog.with_log(fn ->
        :ok = Ash.destroy!(qa, authorize?: false, tenant: tenant)
      end)

      assert :miss = Store.get(qa_key, @ref, "k")
      assert {:ok, "staging", _meta} = Store.get(staging_key, @ref, "k")
      assert {:ok, "live", _meta} = Store.get(tenant, @ref, "k")
    end

    test "the tenant's stores drops every environment's", %{tenant: tenant, qa: qa} do
      qa_key = Scope.environment(tenant, qa.id)
      :ok = Store.put(qa_key, @ref, "k", "qa", limits: limits())
      :ok = Store.put(tenant, @ref, "k", "live", limits: limits())

      assert :ok = Store.drop_tenant(tenant)
      # Listed first: a read counts a miss, which lists the store again.
      assert Store.list_stores(qa_key) == []
      assert :miss = Store.get(qa_key, @ref, "k")
      assert :miss = Store.get(tenant, @ref, "k")
    end

    test "the tenant's drops an environment's read copies held without entries",
         %{tenant: tenant, qa: qa} do
      qa_key = Scope.environment(tenant, qa.id)
      ReadCache.put_counts({qa_key, "kept"}, %{entries: 1, bytes: 1})
      assert qa_key in ReadCache.tenants_here()

      assert :ok = Store.drop_tenant(tenant)
      refute qa_key in ReadCache.tenants_here()
    end
  end

  describe "the MCP store tools" do
    setup %{tenant: tenant} do
      %{admin: TestHelpers.member_with_key(%{id: tenant}, :tenant_admin)}
    end

    defp tool(action, args, actor, tenant) do
      StoreTools
      |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant)
      |> Ash.run_action()
    end

    test "read an environment's entries given its id, the default's without",
         %{tenant: tenant, qa: qa, admin: admin} do
      :ok = Store.put(Scope.environment(tenant, qa.id), @ref, "k", "qa", limits: limits())
      :ok = Store.put(tenant, @ref, "k", "live", limits: limits())

      assert {:ok, %{value: "qa"}} =
               tool(
                 :get_store_entry,
                 %{store: "kept", key: "k", environment_id: qa.id},
                 admin,
                 tenant
               )

      assert {:ok, %{value: "live"}} =
               tool(:get_store_entry, %{store: "kept", key: "k"}, admin, tenant)

      assert {:ok, %{stores: [%{name: "kept"}]}} =
               tool(:list_stores, %{environment_id: qa.id}, admin, tenant)

      assert {:ok, %{deleted: 1}} =
               tool(:clear_store, %{store: "kept", environment_id: qa.id}, admin, tenant)

      assert {:ok, "live", _meta} = Store.get(tenant, @ref, "k")
    end

    test "refuse another tenant's environment", %{tenant: tenant, admin: admin} do
      other = TestHelpers.create_tenant()
      theirs = environment(other.id, "Theirs")

      ExUnit.CaptureLog.with_log(fn ->
        assert {:error, error} =
                 tool(:list_stores, %{environment_id: theirs.id}, admin, tenant)

        assert Exception.message(error) =~ "was not found"
      end)
    end
  end
end
