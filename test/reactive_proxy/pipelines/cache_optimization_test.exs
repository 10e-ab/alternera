defmodule ReactiveProxy.Pipelines.CacheOptimizationTest do
  @moduledoc """
  Tests for the interpreted rule cache: entries stay until a rule change
  invalidates them.
  """
  # Now uses test instance isolation - can run async
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers, only: [assert_eventually: 1]

  alias ReactiveProxy.Accounts
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.Pipeline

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

  describe "rule cache" do
    test "rules stay cached across evaluations until something changes", %{tenant: tenant} do
      # Create a pipeline
      {:ok, _rule} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Test Rule",
            host_pattern: "*.test.com",
            priority: 100,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Apply rules (should cache them internally)
      request = %{
        # Matches *.test.com
        host: "test.test.com",
        method: "GET",
        path: "/test",
        url: "https://test.test.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, _, applied_rules1} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      assert length(applied_rules1) == 1

      # Verify the rule is cached
      assert :ets.lookup(:pipelines_cache, {tenant.id, :pipelines}) != []

      # Apply again immediately (should hit cache)
      {:ok, _, applied_rules2} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # Compare rule ids to verify same rules matched (execution data will differ)
      assert Enum.map(applied_rules1, & &1.id) == Enum.map(applied_rules2, & &1.id)

      # Still cached on a third evaluation: entries have no TTL, only invalidation.
      {:ok, _, applied_rules3} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # Compare rule ids to verify same rules matched
      assert Enum.map(applied_rules1, & &1.id) == Enum.map(applied_rules3, & &1.id)

      # Verify cache is still present
      assert :ets.lookup(:pipelines_cache, {tenant.id, :pipelines}) != []
    end

    test "cache is invalidated when rules change", %{tenant: tenant} do
      # Create initial rule
      {:ok, _rule1} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "First Rule",
            host_pattern: "api.test.com",
            priority: 100,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Apply rules (caches them internally)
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

      # Create another rule (should trigger cache invalidation via PubSub)
      {:ok, _rule2} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Second Rule",
            host_pattern: "www.test.com",
            priority: 50,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Wait for PubSub cache invalidation - poll until new rule is visible
      request_www = %{
        host: "www.test.com",
        method: "GET",
        path: "/test",
        url: "https://www.test.com/test",
        headers: %{},
        query_string: ""
      }

      assert_eventually(fn ->
        # After cache invalidation, we should match www.test.com (the new rule)
        {:ok, _, rules_after_www} =
          Pipelines.Engine.apply_pipelines(request_www, tenant.id)

        assert length(rules_after_www) == 1
      end)

      # And api.test.com should still match (first rule)
      {:ok, _, rules_after_api} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      assert length(rules_after_api) == 1
    end

    test "cache is invalidated when rule is updated", %{tenant: tenant} do
      # Create a rule
      {:ok, rule} =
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

      # Apply rules (caches them internally)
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

      # Update the rule (should trigger cache invalidation)
      {:ok, _updated} =
        rule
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

    test "cache is invalidated when rule is deleted", %{tenant: tenant} do
      # Create two rules
      {:ok, _rule1} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Rule to Keep",
            host_pattern: "keep.test.com",
            priority: 100,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, rule2} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Rule to Delete",
            host_pattern: "delete.test.com",
            priority: 50,
            enabled: true,
            tenant_id: tenant.id
          },
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Apply rules to verify both exist (caches them internally)
      request_keep = %{
        host: "keep.test.com",
        method: "GET",
        path: "/test",
        url: "https://keep.test.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, _, rules_before_keep} =
        Pipelines.Engine.apply_pipelines(request_keep, tenant.id)

      assert length(rules_before_keep) == 1

      # Delete one rule (should trigger cache invalidation)
      :ok = Ash.destroy(rule2, authorize?: false, tenant: tenant.id)

      # Wait for PubSub cache invalidation - poll until deleted rule is gone
      assert_eventually(fn ->
        {:ok, _, rules_after} =
          Pipelines.Engine.apply_pipelines(request_keep, tenant.id)

        assert length(rules_after) == 1
        assert hd(rules_after).name == "Rule to Keep"
      end)
    end
  end

  describe "compiled host patterns" do
    test "a rule returned by apply_pipelines carries its compiled host pattern", %{tenant: tenant} do
      # The matcher's fast path relies on `compile_pipeline/1` attaching the
      # compiled `*.example.com` regex to the rules the engine hands out; a
      # hand-built rule map in the matcher's own tests cannot catch it going
      # missing.
      {:ok, _rule} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Wildcard Rule",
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
