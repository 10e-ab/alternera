defmodule ReactiveProxy.RoutingRules.OverridesValidationTest do
  @moduledoc """
  `Changes.ValidateOverrides` on the rule resource: canonical storage,
  refusal of unreadable values, and the `rule_overrides` licence gate on
  the way in (a write may not introduce or change an override without the
  feature; keeping or removing one stays allowed).
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.RoutingRules.RoutingRule

  setup do
    tenant = ReactiveProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp with_feature(enabled?, fun) do
    Licensing.put_test_override(:features, %{rule_overrides: enabled?})

    try do
      fun.()
    after
      Licensing.delete_test_override(:features)
    end
  end

  defp create_rule(tenant_id, metadata) do
    RoutingRule
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant_id,
        name: "overrides #{System.unique_integer([:positive])}",
        host_pattern: "*.example.test",
        metadata: metadata
      },
      authorize?: false,
      tenant: tenant_id
    )
    |> Ash.create(tenant: tenant_id)
  end

  defp update_rule(rule, tenant_id, attrs) do
    rule
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false, tenant: tenant_id)
    |> Ash.update(tenant: tenant_id)
  end

  defp error_messages({:error, %Ash.Error.Invalid{errors: errors}}) do
    Enum.map(errors, & &1.message)
  end

  test "stores the canonical vocabulary and keeps the other keys", %{tenant_id: tenant_id} do
    with_feature(true, fn ->
      assert {:ok, rule} =
               create_rule(tenant_id, %{
                 "retry_policy" => "safe_methods",
                 "timeout_ms" => "2500",
                 "protocol_preference" => "http2_only",
                 "owner" => "team-a"
               })

      assert rule.metadata == %{
               "retry_policy" => "safe",
               "timeout_ms" => 2500,
               "protocol_preference" => "http2",
               "owner" => "team-a"
             }
    end)
  end

  test "refuses a value it cannot read", %{tenant_id: tenant_id} do
    with_feature(true, fn ->
      result = create_rule(tenant_id, %{"timeout_ms" => 50})
      assert {:error, _} = result
      assert Enum.any?(error_messages(result), &(&1 =~ "timeout_ms=50"))
    end)
  end

  test "without the feature a new override is refused", %{tenant_id: tenant_id} do
    with_feature(false, fn ->
      result = create_rule(tenant_id, %{"timeout_ms" => 2000})
      assert {:error, _} = result
      assert Enum.any?(error_messages(result), &(&1 =~ "rule_overrides"))

      # Metadata without override keys is not gated.
      assert {:ok, _} = create_rule(tenant_id, %{"owner" => "team-a"})
    end)
  end

  test "without the feature a stored override may be kept or removed, not changed",
       %{tenant_id: tenant_id} do
    {:ok, rule} = with_feature(true, fn -> create_rule(tenant_id, %{"timeout_ms" => 2000}) end)

    with_feature(false, fn ->
      # Saving the rule for another reason, overrides unchanged: allowed.
      assert {:ok, kept} =
               update_rule(rule, tenant_id, %{
                 name: "renamed",
                 metadata: %{"timeout_ms" => "2000", "owner" => "x"}
               })

      assert kept.metadata["timeout_ms"] == 2000

      # Changing the override: refused.
      result = update_rule(kept, tenant_id, %{metadata: %{"timeout_ms" => 3000}})
      assert {:error, _} = result
      assert Enum.any?(error_messages(result), &(&1 =~ "rule_overrides"))

      # Removing it: allowed.
      assert {:ok, cleared} = update_rule(kept, tenant_id, %{metadata: %{"owner" => "x"}})
      refute Map.has_key?(cleared.metadata, "timeout_ms")
    end)
  end
end
