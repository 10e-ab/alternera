defmodule Alternera.LicensingTest do
  use ExUnit.Case, async: false

  alias Alternera.Licensing

  describe "pro?/0" do
    test "returns false by default" do
      original = Application.get_env(:alternera, :pro)

      try do
        Application.put_env(:alternera, :pro, false)
        refute Licensing.pro?()
      after
        if is_nil(original),
          do: Application.delete_env(:alternera, :pro),
          else: Application.put_env(:alternera, :pro, original)
      end
    end

    test "returns true when configured" do
      original = Application.get_env(:alternera, :pro)

      try do
        Application.put_env(:alternera, :pro, true)
        assert Licensing.pro?()
      after
        if is_nil(original),
          do: Application.delete_env(:alternera, :pro),
          else: Application.put_env(:alternera, :pro, original)
      end
    end
  end

  describe "feature_enabled?/1" do
    test "defaults to pro?() when no feature override" do
      original_pro = Application.get_env(:alternera, :pro)
      original_features = Application.get_env(:alternera, :features)

      try do
        Application.put_env(:alternera, :pro, false)
        Application.delete_env(:alternera, :features)

        refute Licensing.feature_enabled?(:compiled_pipelines)
        refute Licensing.feature_enabled?(:multi_tenant)

        Application.put_env(:alternera, :pro, true)

        assert Licensing.feature_enabled?(:compiled_pipelines)
        assert Licensing.feature_enabled?(:multi_tenant)
      after
        if is_nil(original_pro),
          do: Application.delete_env(:alternera, :pro),
          else: Application.put_env(:alternera, :pro, original_pro)

        if is_nil(original_features),
          do: Application.delete_env(:alternera, :features),
          else: Application.put_env(:alternera, :features, original_features)
      end
    end

    test "respects per-feature overrides with map config" do
      original_pro = Application.get_env(:alternera, :pro)
      original_features = Application.get_env(:alternera, :features)

      try do
        Application.put_env(:alternera, :pro, false)
        Application.put_env(:alternera, :features, %{compiled_pipelines: true})

        assert Licensing.feature_enabled?(:compiled_pipelines)
        refute Licensing.feature_enabled?(:multi_tenant)
      after
        if is_nil(original_pro),
          do: Application.delete_env(:alternera, :pro),
          else: Application.put_env(:alternera, :pro, original_pro)

        if is_nil(original_features),
          do: Application.delete_env(:alternera, :features),
          else: Application.put_env(:alternera, :features, original_features)
      end
    end

    test "respects per-feature overrides with keyword list config" do
      original_pro = Application.get_env(:alternera, :pro)
      original_features = Application.get_env(:alternera, :features)

      try do
        Application.put_env(:alternera, :pro, false)

        Application.put_env(:alternera, :features,
          compiled_pipelines: true,
          multi_tenant: false
        )

        assert Licensing.feature_enabled?(:compiled_pipelines)
        refute Licensing.feature_enabled?(:multi_tenant)
      after
        if is_nil(original_pro),
          do: Application.delete_env(:alternera, :pro),
          else: Application.put_env(:alternera, :pro, original_pro)

        if is_nil(original_features),
          do: Application.delete_env(:alternera, :features),
          else: Application.put_env(:alternera, :features, original_features)
      end
    end

    test "free-by-default features are enabled without a PRO license" do
      original_pro = Application.get_env(:alternera, :pro)
      original_features = Application.get_env(:alternera, :features)

      try do
        Application.put_env(:alternera, :pro, false)
        Application.delete_env(:alternera, :features)

        # test_staleness is free: enabled even without PRO and without an override.
        assert Licensing.feature_enabled?(:test_staleness)
        assert Licensing.feature_enabled?(:assistant)

        # A still-gated feature stays off, confirming the free default doesn't leak.
        refute Licensing.feature_enabled?(:compiled_pipelines)

        # An explicit override can still force a free feature off (re-gate hook).
        Application.put_env(:alternera, :features, %{test_staleness: false})
        refute Licensing.feature_enabled?(:test_staleness)
      after
        if is_nil(original_pro),
          do: Application.delete_env(:alternera, :pro),
          else: Application.put_env(:alternera, :pro, original_pro)

        if is_nil(original_features),
          do: Application.delete_env(:alternera, :features),
          else: Application.put_env(:alternera, :features, original_features)
      end
    end

    test "secure ingress is free but the companion relay is licensed" do
      original_pro = Application.get_env(:alternera, :pro)
      original_features = Application.get_env(:alternera, :features)

      try do
        Application.put_env(:alternera, :pro, false)
        Application.delete_env(:alternera, :features)

        # TLS + client-cert auth on the proxy port: free, so an unlicensed
        # install is never pushed into cleartext proxy credentials.
        assert Licensing.feature_enabled?(:secure_ingress)

        # The companion relay riding that same TLS leg is the licensed part.
        refute Licensing.feature_enabled?(:secure_relay)

        Application.put_env(:alternera, :pro, true)
        assert Licensing.feature_enabled?(:secure_relay)
      after
        if is_nil(original_pro),
          do: Application.delete_env(:alternera, :pro),
          else: Application.put_env(:alternera, :pro, original_pro)

        if is_nil(original_features),
          do: Application.delete_env(:alternera, :features),
          else: Application.put_env(:alternera, :features, original_features)
      end
    end

    test "raises ArgumentError for unknown features" do
      assert_raise ArgumentError, ~r/Unknown feature: :invalid_feature_name/, fn ->
        Licensing.feature_enabled?(:invalid_feature_name)
      end
    end

    test "all valid features are recognized" do
      original_pro = Application.get_env(:alternera, :pro)

      try do
        Application.put_env(:alternera, :pro, true)

        for feature <- ~w(
          super_admin_bypass multi_tenant compiled_pipelines compiled_tests compiled_proxy_users
          rate_limiting test_staleness metrics resources
        )a do
          assert Licensing.feature_enabled?(feature),
                 "Feature #{feature} should be enabled on PRO"
        end
      after
        if is_nil(original_pro),
          do: Application.delete_env(:alternera, :pro),
          else: Application.put_env(:alternera, :pro, original_pro)
      end
    end
  end

  describe "the pipeline gates" do
    # Pipelines replaced routing rules: the configuration overrides became
    # the Configuration plugin, which needs no licence, and the one compile
    # gate for rules, mocks and spies became one per half.
    test "the old keys are gone and the new ones are features" do
      for old <- [
            :compiled_rules,
            :rule_overrides,
            :configuration_plugin,
            :reverse_proxy,
            :client_auth,
            :pipeline_triggers,
            :auth_profiles,
            :protocol_bridging,
            :variables,
            :scheduled_pipeline_tests,
            :scheduled_probes,
            :scheduled_scenarios
          ] do
        refute old in Licensing.features()
        assert_raise ArgumentError, fn -> Licensing.feature_enabled?(old) end
      end

      for new <- [:compiled_pipelines, :compiled_tests] do
        assert new in Licensing.features()
        assert is_binary(Licensing.description(new))
      end
    end

    test "the two compile gates are independent" do
      on_exit(fn -> Licensing.delete_test_override(:features) end)

      Licensing.put_test_override(:features, %{compiled_pipelines: true, compiled_tests: false})
      assert Licensing.feature_enabled?(:compiled_pipelines)
      refute Licensing.feature_enabled?(:compiled_tests)

      Licensing.put_test_override(:features, %{compiled_pipelines: false, compiled_tests: true})
      refute Licensing.feature_enabled?(:compiled_pipelines)
      assert Licensing.feature_enabled?(:compiled_tests)
    end
  end

  describe "scope/1" do
    defp key(features) do
      %Alternera.Licensing.License{
        id: "k",
        name: "Test",
        issued: ~D[2026-01-01],
        expires: ~D[2027-01-01],
        features: features
      }
    end

    test "a full key licenses all features" do
      assert Licensing.scope(key(nil)) == "all features"
    end

    test "a name that became free is left out" do
      assert Licensing.scope(key(["reverse_proxy", "metrics", "variables"])) == "metrics"
    end

    test "a key naming only free features licenses none" do
      assert Licensing.scope(key(["reverse_proxy", "client_auth"])) == "no licensed features"
    end
  end

  describe "feature_enabled_at_boot?/1" do
    # The snapshot key, as Licensing writes it. The suite boots the app, so a
    # real snapshot is already in persistent_term — save and restore it.
    @snapshot_key {Alternera.Licensing, :boot_features}

    # The live value is driven through the :features config override, which
    # feature_enabled?/1 consults before pro?() or the licence key, so these
    # tests stay deterministic whatever licence state sibling files leave in
    # persistent_term.
    test "a feature missing from a stale snapshot resolves via live config instead of raising" do
      original_snapshot = :persistent_term.get(@snapshot_key, nil)
      original_features = Application.get_env(:alternera, :features)

      try do
        # A snapshot written before :secure_relay existed (node booted, code
        # hot-reloaded): the key is absent, as in the 2026-08-18 incident.
        stale = %{secure_ingress: true, metrics: true}
        :persistent_term.put(@snapshot_key, stale)

        Application.put_env(:alternera, :features, %{secure_relay: true})
        assert Licensing.feature_enabled_at_boot?(:secure_relay)

        Application.put_env(:alternera, :features, %{secure_relay: false})
        refute Licensing.feature_enabled_at_boot?(:secure_relay)

        # The read path never writes: healing belongs to the Loader alone, so
        # per-connection callers cannot race :persistent_term.put/2.
        assert :persistent_term.get(@snapshot_key) == stale
      after
        if is_nil(original_snapshot),
          do: :persistent_term.erase(@snapshot_key),
          else: :persistent_term.put(@snapshot_key, original_snapshot)

        if is_nil(original_features),
          do: Application.delete_env(:alternera, :features),
          else: Application.put_env(:alternera, :features, original_features)
      end
    end

    test "heal_boot_snapshot/0 freezes missing features at their live values" do
      original_snapshot = :persistent_term.get(@snapshot_key, nil)
      original_features = Application.get_env(:alternera, :features)

      try do
        stale = %{secure_ingress: true, metrics: true}
        :persistent_term.put(@snapshot_key, stale)
        Application.put_env(:alternera, :features, %{secure_relay: true})

        # The Loader's reload tick runs this: every missing feature is
        # written back at its current live value.
        assert :ok = Licensing.heal_boot_snapshot()
        assert %{secure_relay: true} = :persistent_term.get(@snapshot_key)

        # Healed means boot-frozen again: a later live flip changes nothing.
        Application.put_env(:alternera, :features, %{secure_relay: false})
        assert Licensing.feature_enabled_at_boot?(:secure_relay)

        # A complete snapshot is left untouched (same map, no rewrite).
        healed = :persistent_term.get(@snapshot_key)
        assert :ok = Licensing.heal_boot_snapshot()
        assert :persistent_term.get(@snapshot_key) == healed
      after
        if is_nil(original_snapshot),
          do: :persistent_term.erase(@snapshot_key),
          else: :persistent_term.put(@snapshot_key, original_snapshot)

        if is_nil(original_features),
          do: Application.delete_env(:alternera, :features),
          else: Application.put_env(:alternera, :features, original_features)
      end
    end

    test "a feature present in the snapshot wins over live config" do
      original_snapshot = :persistent_term.get(@snapshot_key, nil)
      original_features = Application.get_env(:alternera, :features)

      try do
        :persistent_term.put(@snapshot_key, %{secure_relay: false})
        Application.put_env(:alternera, :features, %{secure_relay: true})

        refute Licensing.feature_enabled_at_boot?(:secure_relay)
      after
        if is_nil(original_snapshot),
          do: :persistent_term.erase(@snapshot_key),
          else: :persistent_term.put(@snapshot_key, original_snapshot)

        if is_nil(original_features),
          do: Application.delete_env(:alternera, :features),
          else: Application.put_env(:alternera, :features, original_features)
      end
    end
  end

  describe ":resources (spec 069)" do
    test "is a gated feature with a description" do
      assert :resources in Licensing.features()
      refute :resources in Licensing.free_features()
      assert Licensing.description(:resources) =~ "resource packages"
    end
  end
end
