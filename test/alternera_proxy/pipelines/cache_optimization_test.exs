defmodule AlterneraProxy.Pipelines.CacheOptimizationTest do
  @moduledoc """
  Tests for the interpreted pipeline cache: entries stay until a pipeline change
  invalidates them.
  """
  # Now uses test instance isolation - can run async
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1]

  alias AlterneraProxy.Accounts
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    # Create a tenant with a unique name
    {:ok, tenant} =
      Accounts.Tenant
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Test Tenant #{System.unique_integer([:positive])}"
        },
        authorize?: false
      )
      |> Ash.create()

    {:ok, tenant: tenant}
  end

  describe "pipeline cache" do
    test "pipelines stay cached across evaluations until something changes", %{tenant: tenant} do
      # Create a pipeline
      {:ok, _pipeline} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Test Pipeline",
            host_pattern: "*.test.com",
            priority: 100,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # The create broadcast `{:pipeline_changed, tenant}` before returning,
      # and the application's own engine (not this test's instance) deletes
      # the tenant's cache entry when it gets to that message. On a loaded
      # runner that came after the apply below had filled the entry; a round
      # trip makes sure it is handled first.
      _ = :sys.get_state(Pipelines.Engine)

      # Apply pipelines (should cache them internally)
      request = %{
        # Matches *.test.com
        host: "test.test.com",
        method: "GET",
        path: "/test",
        url: "https://test.test.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, _, applied_pipelines1} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      assert length(applied_pipelines1) == 1

      # Verify the pipeline is cached
      assert :ets.lookup(:pipelines_cache, {tenant.id, :pipelines}) != []

      # Apply again immediately (should hit cache)
      {:ok, _, applied_pipelines2} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # Compare pipeline ids to verify same pipelines matched (execution data will differ)
      assert Enum.map(applied_pipelines1, & &1.id) == Enum.map(applied_pipelines2, & &1.id)

      # Still cached on a third evaluation: entries have no TTL, only invalidation.
      {:ok, _, applied_pipelines3} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # Compare pipeline ids to verify same pipelines matched
      assert Enum.map(applied_pipelines1, & &1.id) == Enum.map(applied_pipelines3, & &1.id)

      # Verify cache is still present
      assert :ets.lookup(:pipelines_cache, {tenant.id, :pipelines}) != []
    end

    test "cache is invalidated when pipelines change", %{tenant: tenant} do
      # Create initial pipeline
      {:ok, _pipeline1} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "First Pipeline",
            host_pattern: "api.test.com",
            priority: 100,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Apply pipelines (caches them internally)
      # The helper uses test.example.com which doesn't match api.test.com
      # So let's use a direct request
      request = %{
        host: "api.test.com",
        method: "GET",
        path: "/test",
        url: "https://api.test.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, _, applied_before} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      assert length(applied_before) == 1

      # Create another pipeline (should trigger cache invalidation via PubSub)
      {:ok, _pipeline2} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Second Pipeline",
            host_pattern: "www.test.com",
            priority: 50,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Wait for PubSub cache invalidation - poll until new pipeline is visible
      request_www = %{
        host: "www.test.com",
        method: "GET",
        path: "/test",
        url: "https://www.test.com/test",
        headers: %{},
        query_string: ""
      }

      assert_eventually(fn ->
        # After cache invalidation, we should match www.test.com (the new pipeline)
        {:ok, _, pipelines_after_www} =
          Pipelines.Engine.apply_pipelines(request_www, tenant.id)

        assert length(pipelines_after_www) == 1
      end)

      # And api.test.com should still match (first pipeline)
      {:ok, _, pipelines_after_api} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      assert length(pipelines_after_api) == 1
    end

    test "cache is invalidated when pipeline is updated", %{tenant: tenant} do
      # Create a pipeline
      {:ok, pipeline} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Original Name",
            host_pattern: "test.com",
            priority: 100,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Apply pipelines (caches them internally)
      request = %{
        host: "test.com",
        method: "GET",
        path: "/test",
        url: "https://test.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, _, applied_before} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      assert length(applied_before) == 1
      assert hd(applied_before).name == "Original Name"

      # Update the pipeline (should trigger cache invalidation)
      {:ok, _updated} =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            name: "Updated Name"
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.update(tenant: tenant.id)

      # Wait for PubSub cache invalidation - poll until updated name is visible
      assert_eventually(fn ->
        {:ok, _, applied_after} =
          Pipelines.Engine.apply_pipelines(request, tenant.id)

        assert length(applied_after) == 1
        assert hd(applied_after).name == "Updated Name"
      end)
    end

    test "cache is invalidated when pipeline is deleted", %{tenant: tenant} do
      # Create two pipelines
      {:ok, _pipeline1} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Pipeline to Keep",
            host_pattern: "keep.test.com",
            priority: 100,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, pipeline2} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Pipeline to Delete",
            host_pattern: "delete.test.com",
            priority: 50,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Apply pipelines to verify both exist (caches them internally)
      request_keep = %{
        host: "keep.test.com",
        method: "GET",
        path: "/test",
        url: "https://keep.test.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, _, pipelines_before_keep} =
        Pipelines.Engine.apply_pipelines(request_keep, tenant.id)

      assert length(pipelines_before_keep) == 1

      # Delete one pipeline (should trigger cache invalidation)
      :ok = Ash.destroy(pipeline2, authorize?: false, tenant: tenant.id)

      # Wait for PubSub cache invalidation - poll until deleted pipeline is gone
      assert_eventually(fn ->
        {:ok, _, pipelines_after} =
          Pipelines.Engine.apply_pipelines(request_keep, tenant.id)

        assert length(pipelines_after) == 1
        assert hd(pipelines_after).name == "Pipeline to Keep"
      end)
    end
  end

  describe "compiled host patterns" do
    test "a pipeline returned by apply_pipelines carries its compiled host pattern", %{
      tenant: tenant
    } do
      # The matcher's fast path relies on `compile_pipeline/1` attaching the
      # compiled `*.example.com` regex to the pipelines the engine hands out; a
      # hand-built pipeline map in the matcher's own tests cannot catch it going
      # missing.
      {:ok, _pipeline} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Wildcard Pipeline",
            host_pattern: "*.example.com",
            priority: 100,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      request = %{
        host: "api.example.com",
        method: "GET",
        path: "/test",
        url: "https://api.example.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, _, [applied]} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      assert %Regex{} = applied.compiled_pattern
      assert Regex.match?(applied.compiled_pattern, "api.example.com")
      refute Regex.match?(applied.compiled_pattern, "api.example.org")
    end
  end
end
