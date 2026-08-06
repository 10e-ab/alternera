defmodule ReactiveProxy.LicensingEnforcementTest do
  @moduledoc """
  Regression tests: licensed features must be blocked at the action/data layer on
  the free tier, not merely hidden in the UI. Each test flips the relevant feature
  off (via the `:features` config override, `pro` stays true so *other* features
  remain enabled) and asserts the enforcing entry path denies the operation. A
  positive control (feature on) is included wherever cheap, so a test can't pass
  just because the setup errored for an unrelated reason.

  Covers the six leaks fixed alongside `docs/LICENSED_FEATURES.md`:
  `multi_tenant`, `test_staleness`, `rate_limiting`, `compiled_rules`,
  `compiled_proxy_users`, `protocol_bridging`.

  Also covers the inverse guarantee: moves BACK to the free-tier default
  (disable rate limiting, bridging policy → :any, clear a version pin, remove a
  member, deactivate compiled rules) must stay allowed with the feature off, so
  a downgraded install is never locked into licensed settings.
  """
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Accounts.UserTenantMembership
  alias ReactiveProxy.Mcp.{AdminTools, RulesTools, SettingsTools}
  alias ReactiveProxy.RoutingRules.CompilationSupervisor
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.TestHelpers
  alias ReactiveProxy.Testing.AuthHostMatcher
  alias ReactiveProxy.Testing.TestUpdateCandidate
  alias ReactiveProxy.Workers.TestStalenessChecker

  # Run `fun` with a single licensing feature forced off. Preserves any other
  # keys already in the `:features` config (e.g. probes_enabled) and restores the
  # original value afterward.
  defp with_feature_disabled(feature, fun) do
    original = Application.get_env(:reactive_proxy, :features)

    base =
      case original do
        m when is_map(m) -> m
        kw when is_list(kw) -> Map.new(kw)
        _ -> %{}
      end

    Application.put_env(:reactive_proxy, :features, Map.put(base, feature, false))

    try do
      fun.()
    after
      if is_nil(original),
        do: Application.delete_env(:reactive_proxy, :features),
        else: Application.put_env(:reactive_proxy, :features, original)
    end
  end

  # Run `fun` with the PRO flag forced to `value`, restoring the original after.
  defp with_pro(value, fun) do
    original = Application.get_env(:reactive_proxy, :pro)
    Application.put_env(:reactive_proxy, :pro, value)

    try do
      fun.()
    after
      if is_nil(original),
        do: Application.delete_env(:reactive_proxy, :pro),
        else: Application.put_env(:reactive_proxy, :pro, original)
    end
  end

  # MCP tools are Ash generic actions authorized by ApiKeyRole, which only
  # inspects actor.__metadata__.api_key.role — a plain-map actor suffices.
  defp api_actor(role), do: %{__metadata__: %{api_key: %{role: role}}}

  defp run_mcp(mod, action, args, tenant, role) do
    mod
    |> Ash.ActionInput.for_action(action, args, actor: api_actor(role), tenant: tenant.id)
    |> Ash.run_action()
  end

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  describe "multi_tenant" do
    test "MCP add_tenant_member is blocked when disabled", %{tenant: tenant} do
      user = TestHelpers.create_user()

      # Positive control: allowed when the feature is on.
      assert {:ok, _} =
               run_mcp(
                 AdminTools,
                 :add_tenant_member,
                 %{user_id: user.id, role: :tenant_admin},
                 tenant,
                 :tenant_admin
               )

      other = TestHelpers.create_user()

      with_feature_disabled(:multi_tenant, fn ->
        assert {:error, _} =
                 run_mcp(
                   AdminTools,
                   :add_tenant_member,
                   %{user_id: other.id, role: :tenant_admin},
                   tenant,
                   :tenant_admin
                 )
      end)
    end

    test "data-layer UserTenantMembership create is forbidden when disabled", %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")
      new_user = TestHelpers.create_user()

      with_feature_disabled(:multi_tenant, fn ->
        assert {:error, %Ash.Error.Forbidden{}} =
                 UserTenantMembership
                 |> Ash.Changeset.for_create(
                   :create,
                   %{user_id: new_user.id, tenant_id: tenant.id, role: :test_admin},
                   actor: admin,
                   tenant: tenant.id
                 )
                 |> Ash.create(tenant: tenant.id)
      end)
    end

    test "membership destroy stays allowed when disabled (revert to free tier)", %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")
      other = TestHelpers.create_user()
      membership = TestHelpers.create_membership(other, tenant, "test_admin")

      with_feature_disabled(:multi_tenant, fn ->
        assert :ok = UserTenantMembership.destroy(membership, actor: admin, tenant: tenant.id)
      end)
    end
  end

  describe "rate_limiting" do
    test "MCP update_tenant_rate_limits is blocked when disabled", %{tenant: tenant} do
      with_feature_disabled(:rate_limiting, fn ->
        assert {:error, _} =
                 run_mcp(
                   SettingsTools,
                   :update_tenant_rate_limits,
                   %{rate_limit_enabled: true},
                   tenant,
                   :tenant_admin
                 )
      end)

      # Verify it did NOT persist.
      {:ok, reloaded} = Ash.get(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false)
      refute reloaded.rate_limit_enabled
    end

    test "disabling rate limiting stays allowed when disabled (revert to free tier)", %{
      tenant: tenant
    } do
      # Simulate a licensed install that enabled rate limiting, then downgraded.
      # (Enabling requires at least one configured limit.)
      {:ok, tenant} =
        Ash.update(tenant, %{rate_limit_enabled: true, rate_limit_http_per_second: 100},
          action: :update_rate_limits,
          authorize?: false
        )

      with_feature_disabled(:rate_limiting, fn ->
        assert {:ok, _} =
                 run_mcp(
                   SettingsTools,
                   :update_tenant_rate_limits,
                   %{rate_limit_enabled: false},
                   tenant,
                   :tenant_admin
                 )
      end)

      {:ok, reloaded} = Ash.get(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false)
      refute reloaded.rate_limit_enabled
    end

    test "data-layer rate_limit_enabled -> false is allowed when disabled", %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      {:ok, tenant} =
        Ash.update(tenant, %{rate_limit_enabled: true, rate_limit_http_per_second: 100},
          action: :update_rate_limits,
          authorize?: false
        )

      with_feature_disabled(:rate_limiting, fn ->
        assert {:ok, updated} =
                 Ash.update(tenant, %{rate_limit_enabled: false},
                   action: :update_rate_limits,
                   actor: admin,
                   tenant: tenant.id
                 )

        refute updated.rate_limit_enabled
      end)
    end
  end

  describe "protocol_bridging" do
    test "MCP update_tenant_protocol strips the bridging policy when disabled", %{tenant: tenant} do
      with_feature_disabled(:protocol_bridging, fn ->
        run_mcp(
          SettingsTools,
          :update_tenant_protocol,
          %{protocol_bridging: :same_only},
          tenant,
          :tenant_admin
        )
      end)

      {:ok, reloaded} = Ash.get(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false)
      # Stripped -> stays at the default (:any), never :same_only.
      assert reloaded.protocol_bridging in [nil, :any]
    end

    test "reverting the bridging policy to :any stays allowed when disabled", %{tenant: tenant} do
      # Simulate a licensed install that restricted bridging, then downgraded.
      {:ok, tenant} =
        Ash.update(tenant, %{protocol_bridging: :same_only},
          action: :update_protocol,
          authorize?: false
        )

      with_feature_disabled(:protocol_bridging, fn ->
        assert {:ok, _} =
                 run_mcp(
                   SettingsTools,
                   :update_tenant_protocol,
                   %{protocol_bridging: :any},
                   tenant,
                   :tenant_admin
                 )
      end)

      {:ok, reloaded} = Ash.get(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false)
      assert reloaded.protocol_bridging == :any
    end
  end

  describe "compiled_rules" do
    test "CompilationSupervisor.compile_tenant is blocked when disabled", %{tenant: tenant} do
      with_feature_disabled(:compiled_rules, fn ->
        assert {:error, :feature_not_enabled} = CompilationSupervisor.compile_tenant(tenant.id)
      end)
    end

    test "MCP deactivate_rules stays allowed when disabled (revert to interpreted)", %{
      tenant: tenant
    } do
      with_feature_disabled(:compiled_rules, fn ->
        # No compiled rules exist for this tenant; the point is that the call
        # proceeds past the license gate instead of erroring with
        # "Rule compilation requires a license".
        assert {:ok, %{status: "idle"}} =
                 run_mcp(RulesTools, :deactivate_rules, %{}, tenant, :tenant_admin)
      end)
    end
  end

  describe "compiled_proxy_users" do
    test "data-layer version pin is forbidden when disabled", %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")
      proxy_user = TestHelpers.create_proxy_user(tenant)

      with_feature_disabled(:compiled_proxy_users, fn ->
        assert {:error, %Ash.Error.Forbidden{}} =
                 proxy_user
                 |> Ash.Changeset.for_update(:update, %{mock_version: 1},
                   actor: admin,
                   tenant: tenant.id
                 )
                 |> Ash.update(actor: admin, authorize?: true, tenant: tenant.id)
      end)
    end

    test "clearing a version pin stays allowed when disabled (revert to free tier)", %{
      tenant: tenant
    } do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")
      proxy_user = TestHelpers.create_proxy_user(tenant)

      # Simulate a licensed install that pinned a version, then downgraded.
      {:ok, pinned} =
        Ash.update(proxy_user, %{mock_version: 1}, authorize?: false, tenant: tenant.id)

      with_feature_disabled(:compiled_proxy_users, fn ->
        assert {:ok, cleared} =
                 pinned
                 |> Ash.Changeset.for_update(:update, %{mock_version: nil},
                   actor: admin,
                   tenant: tenant.id
                 )
                 |> Ash.update(actor: admin, authorize?: true, tenant: tenant.id)

        assert is_nil(cleared.mock_version)
      end)
    end
  end

  describe "test_staleness" do
    test "worker returns a tagged {:ok, _} (not bare :ok) when disabled", %{tenant: tenant} do
      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => Ecto.UUID.generate()}}

      with_feature_disabled(:test_staleness, fn ->
        assert {:ok, %{skipped: true}} = TestStalenessChecker.perform(job)
      end)
    end

    test "data-layer TestUpdateCandidate create is forbidden when disabled", %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      changeset =
        Ash.Changeset.for_create(
          TestUpdateCandidate,
          :create,
          %{
            tenant_id: tenant.id,
            test_id: Ecto.UUID.generate(),
            exchange_id: Ecto.UUID.generate()
          },
          actor: admin,
          tenant: tenant.id
        )

      # Positive control: the create is authorized when the feature is on.
      assert Ash.can?(changeset, admin, tenant: tenant.id)

      with_feature_disabled(:test_staleness, fn ->
        refute Ash.can?(changeset, admin, tenant: tenant.id)
      end)
    end

    test "the scheduled fan-out (cron) is PRO-only even though staleness is free" do
      # Empty-args job = the cron fan-out entry. `:test_staleness` is free, so the
      # top-level gate passes, but the automated scan itself requires PRO.
      cron_job = %Oban.Job{args: %{}}

      with_pro(false, fn ->
        assert {:ok, %{skipped: true, reason: :scheduled_scan_requires_pro}} =
                 TestStalenessChecker.perform(cron_job)
      end)
    end

    test "a per-test (manual) job stays free — not PRO-gated", %{tenant: tenant} do
      # The manual "Check Staleness" button enqueues a per-test job; it must run
      # on the free tier. A non-existent test just reports test_found: false —
      # the point is it is NOT licensing-skipped.
      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => Ecto.UUID.generate()}}

      with_pro(false, fn ->
        assert {:ok, %{test_found: false}} = TestStalenessChecker.perform(job)
      end)
    end
  end

  describe "advanced_staleness" do
    test "the fan-out skips when the feature is disabled even on PRO" do
      cron_job = %Oban.Job{args: %{}}

      # `pro` stays true (test config), only the feature flag is off.
      with_feature_disabled(:advanced_staleness, fn ->
        assert {:ok, %{skipped: true, reason: :scheduled_scan_requires_pro}} =
                 TestStalenessChecker.perform(cron_job)
      end)
    end

    test "changing any staleness_* tuning field is blocked at the data layer when disabled",
         %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      non_default_changes = [
        %{staleness_sample_size: 5},
        %{staleness_similarity_threshold: 0.9},
        %{staleness_window_hours: 48},
        %{staleness_check_interval_hours: 12},
        %{staleness_max_pending_candidates: 20}
      ]

      changesets =
        for changes <- non_default_changes do
          changeset =
            tenant
            |> Ash.Changeset.for_update(:update_testing, changes,
              actor: admin,
              tenant: tenant.id
            )

          # Positive control: settable when the feature is on.
          assert Ash.can?(changeset, admin, tenant: tenant.id),
                 "expected #{inspect(changes)} to be allowed while licensed"

          {changes, changeset}
        end

      with_feature_disabled(:advanced_staleness, fn ->
        for {changes, changeset} <- changesets do
          refute Ash.can?(changeset, admin, tenant: tenant.id),
                 "expected #{inspect(changes)} to be forbidden while unlicensed"
        end
      end)
    end

    test "reverting a staleness field to its default stays allowed when disabled",
         %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      # Move it off the default while licensed, so writing the default back is a
      # real change rather than a no-op the gate ignores.
      {:ok, tenant} =
        tenant
        |> Ash.Changeset.for_update(:update_testing, %{staleness_check_interval_hours: 12},
          actor: admin,
          tenant: tenant.id
        )
        |> Ash.update(tenant: tenant.id)

      revert =
        tenant
        |> Ash.Changeset.for_update(:update_testing, %{staleness_check_interval_hours: 4},
          actor: admin,
          tenant: tenant.id
        )

      with_feature_disabled(:advanced_staleness, fn ->
        assert Ash.can?(revert, admin, tenant: tenant.id)
      end)
    end

    test "a downgraded tenant runs with default tuning, not stored licensed values",
         %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      # Tune while licensed.
      {:ok, tenant} =
        tenant
        |> Ash.Changeset.for_update(
          :update_testing,
          %{staleness_sample_size: 99, staleness_similarity_threshold: 0.99},
          actor: admin,
          tenant: tenant.id
        )
        |> Ash.update(tenant: tenant.id)

      licensed = TestStalenessChecker.effective_staleness_settings(tenant)
      assert licensed.sample_size == 99
      assert licensed.threshold == 0.99

      # After a license lapse the stored values must not leak into (manual)
      # checks — same contract as Tenant.effective_partition_interval/1.
      with_feature_disabled(:advanced_staleness, fn ->
        downgraded = TestStalenessChecker.effective_staleness_settings(tenant)
        assert downgraded.sample_size == 10
        assert downgraded.threshold == 0.7
        assert downgraded.window_hours == 24
        assert downgraded.check_interval_hours == 4
        assert downgraded.max_pending == 10
      end)
    end

    test "re-casting the CURRENT licensed value alongside an unrelated change stays allowed when disabled",
         %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      # Tune away from the default while licensed.
      {:ok, tenant} =
        tenant
        |> Ash.Changeset.for_update(:update_testing, %{staleness_sample_size: 20},
          actor: admin,
          tenant: tenant.id
        )
        |> Ash.update(tenant: tenant.id)

      # Regression (claude-review on PR #74): a form save that round-trips the
      # stored value while flipping an unrelated field must not be forbidden
      # after a downgrade — a no-op write is not a change.
      with_feature_disabled(:advanced_staleness, fn ->
        assert {:ok, updated} =
                 tenant
                 |> Ash.Changeset.for_update(
                   :update_testing,
                   %{staleness_sample_size: 20, auto_mock_create_enabled: false},
                   actor: admin,
                   tenant: tenant.id
                 )
                 |> Ash.update(tenant: tenant.id)

        assert updated.auto_mock_create_enabled == false
        assert updated.staleness_sample_size == 20

        # ...while actually CHANGING the licensed value stays forbidden.
        refute tenant
               |> Ash.Changeset.for_update(:update_testing, %{staleness_sample_size: 21},
                 actor: admin,
                 tenant: tenant.id
               )
               |> Ash.can?(admin, tenant: tenant.id)
      end)
    end

    test "the non-staleness testing settings stay settable when disabled", %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      # The gate must not over-match the rest of update_testing (auto-mock
      # toggles, ignore rules stay free).
      with_feature_disabled(:advanced_staleness, fn ->
        assert {:ok, updated} =
                 tenant
                 |> Ash.Changeset.for_update(:update_testing, %{auto_mock_create_enabled: false},
                   actor: admin,
                   tenant: tenant.id
                 )
                 |> Ash.update(tenant: tenant.id)

        assert updated.auto_mock_create_enabled == false
      end)
    end
  end

  describe "version_history" do
    test "reading version history is forbidden at the data layer when disabled", %{
      tenant: tenant
    } do
      user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
      {:ok, test} = create_versioned_test(tenant, user)

      require Ash.Query

      query =
        ReactiveProxy.Testing.Test.Version
        |> Ash.Query.filter(version_source_id == ^test.id)

      # Positive control: readable through the authorized (JSON:API) path when on.
      assert {:ok, [_ | _]} = Ash.read(query, actor: user, tenant: tenant.id, authorize?: true)

      # Disabled: Ash filters unauthorized reads to an empty set (same "blocked"
      # shape as the `variables` / `TestUpdateCandidate` read gates). No version
      # rows reach the JSON:API caller.
      with_feature_disabled(:version_history, fn ->
        assert {:ok, []} = Ash.read(query, actor: user, tenant: tenant.id, authorize?: true)
      end)
    end

    test "paper-trail writes still succeed when version_history is disabled", %{tenant: tenant} do
      user = TestHelpers.create_user(%{current_tenant_id: tenant.id})

      with_feature_disabled(:version_history, fn ->
        # The version READ gate must never block the internal version WRITE that
        # AshPaperTrail performs on every parent change — otherwise every parent
        # create/update would fail on the free tier.
        assert {:ok, test} = create_versioned_test(tenant, user)

        assert {:ok, _} =
                 test
                 |> Ash.Changeset.for_update(:update, %{status_code: 404},
                   tenant: tenant.id,
                   actor: user
                 )
                 |> Ash.update(tenant: tenant.id)

        require Ash.Query

        versions =
          ReactiveProxy.Testing.Test.Version
          |> Ash.Query.filter(version_source_id == ^test.id)
          |> Ash.read!(authorize?: false, tenant: tenant.id)

        assert length(versions) == 2
      end)
    end
  end

  describe "auth_profiles" do
    test "creating an auth profile is blocked at the data layer when disabled", %{tenant: tenant} do
      user = TestHelpers.create_user()

      {:ok, _} =
        run_mcp(
          AdminTools,
          :add_tenant_member,
          %{user_id: user.id, role: :tenant_admin},
          tenant,
          :tenant_admin
        )

      changeset =
        ReactiveProxy.Testing.AuthProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "P1",
            host_pattern: "api.example.com",
            grant_type: :static_token,
            static_token: "tok"
          },
          tenant: tenant.id,
          actor: user
        )

      # Positive control: a tenant_admin can create when the feature is on.
      assert Ash.can?(changeset, user, tenant: tenant.id)

      with_feature_disabled(:auth_profiles, fn ->
        refute Ash.can?(changeset, user, tenant: tenant.id)
      end)
    end

    test "MCP create_auth_profile is blocked when disabled", %{tenant: tenant} do
      args = %{
        name: "P-MCP-#{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        grant_type: :static_token,
        static_token: "tok"
      }

      # Positive control.
      assert {:ok, _} = run_mcp(AdminTools, :create_auth_profile, args, tenant, :tenant_admin)

      with_feature_disabled(:auth_profiles, fn ->
        assert {:error, _} =
                 run_mcp(AdminTools, :create_auth_profile, args, tenant, :tenant_admin)
      end)
    end

    test "runtime host matcher applies no profile when disabled", %{tenant: tenant} do
      {:ok, _profile} =
        ReactiveProxy.Testing.AuthProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "P-rt",
            host_pattern: "api.example.com",
            grant_type: :static_token,
            static_token: "tok"
          },
          tenant: tenant.id
        )
        |> Ash.create(tenant: tenant.id, authorize?: false)

      on_exit(fn -> AuthHostMatcher.invalidate(tenant.id) end)

      # Positive control: matches when the feature is on.
      assert {:ok, _} = AuthHostMatcher.match(tenant.id, "api.example.com")

      # Fully gated: the runtime applies no profile at all when disabled.
      with_feature_disabled(:auth_profiles, fn ->
        assert :nomatch = AuthHostMatcher.match(tenant.id, "api.example.com")
      end)
    end
  end

  describe "advanced_retention" do
    test "changing a per-table retention field is blocked at the data layer when disabled", %{
      tenant: tenant
    } do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      changeset =
        tenant
        |> Ash.Changeset.for_update(:update, %{websocket_sessions_retention: 8},
          actor: admin,
          tenant: tenant.id
        )

      # Positive control: per-table retention is settable when the feature is on.
      assert Ash.can?(changeset, admin, tenant: tenant.id)

      with_feature_disabled(:advanced_retention, fn ->
        refute Ash.can?(changeset, admin, tenant: tenant.id)
      end)
    end

    test "reverting a per-table retention field to its (function) default stays allowed when disabled",
         %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      default = Defaults.websocket_retention_default()

      # Move it off the default while licensed, so writing the default back is a
      # real change rather than a no-op the gate ignores.
      {:ok, tenant} =
        tenant
        |> Ash.Changeset.for_update(:update, %{websocket_sessions_retention: default + 1},
          actor: admin,
          tenant: tenant.id
        )
        |> Ash.update(tenant: tenant.id)

      revert =
        tenant
        |> Ash.Changeset.for_update(:update, %{websocket_sessions_retention: default},
          actor: admin,
          tenant: tenant.id
        )

      # Downgrade-safety: writing the current default back must stay allowed even
      # though the default is produced by a 0-arity function (sets_non_default?/3
      # evaluates it). Without that, these fields would be permanently frozen.
      with_feature_disabled(:advanced_retention, fn ->
        assert Ash.can?(revert, admin, tenant: tenant.id)
      end)
    end

    test "the free retention value (http_exchanges_retention) stays settable when disabled, incl. 0",
         %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      with_feature_disabled(:advanced_retention, fn ->
        # 0 = keep forever is now a valid value (min 1 -> 0), and this field is
        # not part of the advanced_retention gate.
        assert {:ok, updated} =
                 tenant
                 |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 0},
                   actor: admin,
                   tenant: tenant.id
                 )
                 |> Ash.update(tenant: tenant.id)

        assert updated.http_exchanges_retention == 0
      end)
    end

    test "MCP update_tenant_retention strips per-table fields when disabled", %{tenant: tenant} do
      with_feature_disabled(:advanced_retention, fn ->
        # http_exchanges_retention (free) is applied; the gated per-table field
        # is stripped rather than rejected.
        assert {:ok, _} =
                 run_mcp(
                   SettingsTools,
                   :update_tenant_retention,
                   %{http_exchanges_retention: 6, websocket_sessions_retention: 9},
                   tenant,
                   :tenant_admin
                 )

        {:ok, reloaded} = Ash.get(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false)
        assert reloaded.http_exchanges_retention == 6
        refute reloaded.websocket_sessions_retention == 9
      end)
    end
  end

  defp create_versioned_test(tenant, user) do
    ReactiveProxy.Testing.Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Version Gate #{System.unique_integer([:positive])}",
        type: :mock,
        status_code: 200
      },
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end
end
