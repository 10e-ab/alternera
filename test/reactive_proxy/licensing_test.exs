defmodule ReactiveProxy.LicensingTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Licensing

  describe "pro?/0" do
    test "returns false by default" do
      original = Application.get_env(:reactive_proxy, :pro)

      try do
        Application.put_env(:reactive_proxy, :pro, false)
        refute Licensing.pro?()
      after
        if is_nil(original),
          do: Application.delete_env(:reactive_proxy, :pro),
          else: Application.put_env(:reactive_proxy, :pro, original)
      end
    end

    test "returns true when configured" do
      original = Application.get_env(:reactive_proxy, :pro)

      try do
        Application.put_env(:reactive_proxy, :pro, true)
        assert Licensing.pro?()
      after
        if is_nil(original),
          do: Application.delete_env(:reactive_proxy, :pro),
          else: Application.put_env(:reactive_proxy, :pro, original)
      end
    end
  end

  describe "feature_enabled?/1" do
    test "defaults to pro?() when no feature override" do
      original_pro = Application.get_env(:reactive_proxy, :pro)
      original_features = Application.get_env(:reactive_proxy, :features)

      try do
        Application.put_env(:reactive_proxy, :pro, false)
        Application.delete_env(:reactive_proxy, :features)

        refute Licensing.feature_enabled?(:compiled_rules)
        refute Licensing.feature_enabled?(:multi_tenant)

        Application.put_env(:reactive_proxy, :pro, true)

        assert Licensing.feature_enabled?(:compiled_rules)
        assert Licensing.feature_enabled?(:multi_tenant)
      after
        if is_nil(original_pro),
          do: Application.delete_env(:reactive_proxy, :pro),
          else: Application.put_env(:reactive_proxy, :pro, original_pro)

        if is_nil(original_features),
          do: Application.delete_env(:reactive_proxy, :features),
          else: Application.put_env(:reactive_proxy, :features, original_features)
      end
    end

    test "respects per-feature overrides with map config" do
      original_pro = Application.get_env(:reactive_proxy, :pro)
      original_features = Application.get_env(:reactive_proxy, :features)

      try do
        Application.put_env(:reactive_proxy, :pro, false)
        Application.put_env(:reactive_proxy, :features, %{compiled_rules: true})

        assert Licensing.feature_enabled?(:compiled_rules)
        refute Licensing.feature_enabled?(:multi_tenant)
      after
        if is_nil(original_pro),
          do: Application.delete_env(:reactive_proxy, :pro),
          else: Application.put_env(:reactive_proxy, :pro, original_pro)

        if is_nil(original_features),
          do: Application.delete_env(:reactive_proxy, :features),
          else: Application.put_env(:reactive_proxy, :features, original_features)
      end
    end

    test "respects per-feature overrides with keyword list config" do
      original_pro = Application.get_env(:reactive_proxy, :pro)
      original_features = Application.get_env(:reactive_proxy, :features)

      try do
        Application.put_env(:reactive_proxy, :pro, false)
        Application.put_env(:reactive_proxy, :features, compiled_rules: true, multi_tenant: false)

        assert Licensing.feature_enabled?(:compiled_rules)
        refute Licensing.feature_enabled?(:multi_tenant)
      after
        if is_nil(original_pro),
          do: Application.delete_env(:reactive_proxy, :pro),
          else: Application.put_env(:reactive_proxy, :pro, original_pro)

        if is_nil(original_features),
          do: Application.delete_env(:reactive_proxy, :features),
          else: Application.put_env(:reactive_proxy, :features, original_features)
      end
    end

    test "raises ArgumentError for unknown features" do
      assert_raise ArgumentError, ~r/Unknown feature: :invalid_feature_name/, fn ->
        Licensing.feature_enabled?(:invalid_feature_name)
      end
    end

    test "all valid features are recognized" do
      original_pro = Application.get_env(:reactive_proxy, :pro)

      try do
        Application.put_env(:reactive_proxy, :pro, true)

        for feature <- ~w(
          super_admin_bypass multi_tenant compiled_rules compiled_proxy_users
          protocol_bridging rate_limiting scheduled_probes scheduled_scenarios
          test_staleness metrics variables
        )a do
          assert Licensing.feature_enabled?(feature),
                 "Feature #{feature} should be enabled on PRO"
        end
      after
        if is_nil(original_pro),
          do: Application.delete_env(:reactive_proxy, :pro),
          else: Application.put_env(:reactive_proxy, :pro, original_pro)
      end
    end
  end
end
