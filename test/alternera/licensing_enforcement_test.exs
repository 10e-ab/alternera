defmodule Alternera.LicensingEnforcementTest do
  @moduledoc """
  Regression tests: licensed features must be blocked at the action/data layer on
  the free tier, not merely hidden in the UI. Each test flips the relevant feature
  off (via the `:features` config override, `pro` stays true so *other* features
  remain enabled) and asserts the enforcing entry path denies the operation. A
  positive control (feature on) is included wherever cheap, so a test can't pass
  just because the setup errored for an unrelated reason.

  Covers the leaks fixed alongside `docs/LICENSED_FEATURES.md`:
  `multi_tenant`, `test_staleness`, `rate_limiting`, `compiled_pipelines`,
  `compiled_proxy_users`.

  Also covers the inverse guarantee: moves BACK to the free-tier default
  (disable rate limiting, clear a version pin, remove a member, deactivate
  compiled pipelines) must stay allowed with the feature off, so a downgraded
  install is never locked into licensed settings.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Licensing
  alias Alternera.Mcp.AdminTools
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Mcp.SettingsTools
  alias Alternera.Pipelines.CompilationSupervisor
  alias Alternera.Settings.Defaults
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment
  alias Alternera.Testing.TestUpdateCandidate
  alias Alternera.Workers.TestStalenessChecker

  # Run `fun` with a single licensing feature forced off. Preserves any other
  # keys already in the `:features` config (e.g. probes_enabled) and drops the
  # override afterward. The override is scoped to this process, not global, so
  # the module can stay async.
  defp with_feature_disabled(feature, fun) do
    original = Application.get_env(:alternera, :features)

    base =
      case original do
        m when is_map(m) -> m
        kw when is_list(kw) -> Map.new(kw)
        _ -> %{}
      end

    Licensing.put_test_override(:features, Map.put(base, feature, false))

    try do
      fun.()
    after
      Licensing.delete_test_override(:features)
    end
  end

  # Run `fun` with the PRO flag forced to `value`, restoring the original after.
  defp with_pro(value, fun) do
    Licensing.put_test_override(:pro, value)

    try do
      fun.()
    after
      Licensing.delete_test_override(:pro)
    end
  end

  # MCP tools are Ash generic actions authorized by ApiKeyRole, which now
  # judges the actor's EFFECTIVE role (Alternera.Accounts.EffectiveRole:
  # the lower of the key's role and the user's CURRENT membership role in
  # `tenant`) — a plain-map actor with no real membership no longer
  # authorizes anything, so this is a real member carrying a key of `role`.
  defp api_actor(tenant, role), do: TestHelpers.member_with_key(tenant, role)

  defp run_mcp(mod, action, args, tenant, role) do
    mod
    |> Ash.ActionInput.for_action(action, args, actor: api_actor(tenant, role), tenant: tenant.id)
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

  describe "masking_access" do
    test "MCP add_tenant_member with view_unmasked is blocked when disabled", %{tenant: tenant} do
      user = TestHelpers.create_user()

      with_feature_disabled(:masking_access, fn ->
        assert {:error, _} =
                 run_mcp(
                   AdminTools,
                   :add_tenant_member,
                   %{user_id: user.id, role: :log_viewer, view_unmasked: true},
                   tenant,
                   :tenant_admin
                 )
      end)

      # Positive control: allowed once the feature is on.
      assert {:ok, membership} =
               run_mcp(
                 AdminTools,
                 :add_tenant_member,
                 %{user_id: user.id, role: :log_viewer, view_unmasked: true},
                 tenant,
                 :tenant_admin
               )

      assert membership.view_unmasked
    end

    test "MCP update_member_role clearing view_unmasked stays allowed when disabled", %{
      tenant: tenant
    } do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")
      other = TestHelpers.create_user()
      membership = TestHelpers.create_membership(other, tenant, "log_viewer")

      membership
      |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
        actor: Alternera.SystemActor.new()
      )
      |> Ash.update!()

      with_feature_disabled(:masking_access, fn ->
        assert {:ok, result} =
                 run_mcp(
                   AdminTools,
                   :update_member_role,
                   %{membership_id: membership.id, view_unmasked: false},
                   tenant,
                   :tenant_admin
                 )

        refute result.view_unmasked
      end)
    end

    test "data-layer UserTenantMembership create is forbidden when disabled", %{tenant: tenant} do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")
      new_user = TestHelpers.create_user()

      with_feature_disabled(:masking_access, fn ->
        assert {:error, %Ash.Error.Invalid{} = error} =
                 UserTenantMembership
                 |> Ash.Changeset.for_create(
                   :create,
                   %{
                     user_id: new_user.id,
                     tenant_id: tenant.id,
                     role: :log_viewer,
                     view_unmasked: true
                   },
                   actor: admin,
                   tenant: tenant.id
                 )
                 |> Ash.create(tenant: tenant.id, authorize?: false)

        assert Exception.message(error) =~ "masking_access"
      end)
    end

    test "Tenant allow_filter_on_masked_data is stripped by the MCP settings tool when disabled",
         %{tenant: tenant} do
      with_feature_disabled(:masking_access, fn ->
        assert {:ok, result} =
                 run_mcp(
                   SettingsTools,
                   :update_tenant_masking,
                   %{allow_filter_on_masked_data: true},
                   tenant,
                   :tenant_admin
                 )

        assert result.id == tenant.id
        reloaded = Ash.get!(Alternera.Accounts.Tenant, tenant.id, authorize?: false)
        refute reloaded.allow_filter_on_masked_data
      end)

      # Positive control: applied once the feature is on.
      assert {:ok, _result} =
               run_mcp(
                 SettingsTools,
                 :update_tenant_masking,
                 %{allow_filter_on_masked_data: true},
                 tenant,
                 :tenant_admin
               )

      reloaded = Ash.get!(Alternera.Accounts.Tenant, tenant.id, authorize?: false)
      assert reloaded.allow_filter_on_masked_data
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
      {:ok, reloaded} = Ash.get(Alternera.Accounts.Tenant, tenant.id, authorize?: false)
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

      {:ok, reloaded} = Ash.get(Alternera.Accounts.Tenant, tenant.id, authorize?: false)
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

  describe "compiled_pipelines" do
    test "CompilationSupervisor.compile_tenant is blocked when disabled", %{tenant: tenant} do
      with_feature_disabled(:compiled_pipelines, fn ->
        assert {:error, :feature_not_enabled} = CompilationSupervisor.compile_tenant(tenant.id)
      end)
    end

    test "MCP deactivate_compiled_pipelines stays allowed when disabled (revert to interpreted)",
         %{
           tenant: tenant
         } do
      with_feature_disabled(:compiled_pipelines, fn ->
        # No compiled pipelines exist for this tenant; the point is that the call
        # proceeds past the license gate instead of erroring with
        # "Pipeline compilation requires a license".
        assert {:ok, %{status: "idle"}} =
                 run_mcp(
                   PipelinesTools,
                   :deactivate_compiled_pipelines,
                   %{},
                   tenant,
                   :tenant_admin
                 )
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

    test "MCP update_proxy_user refuses to SET a pin when disabled", %{tenant: tenant} do
      proxy_user = TestHelpers.create_proxy_user(tenant)

      with_feature_disabled(:compiled_proxy_users, fn ->
        assert {:error, _} =
                 run_mcp(
                   AdminTools,
                   :update_proxy_user,
                   %{proxy_user_id: proxy_user.id, mock_version: 3},
                   tenant,
                   :tenant_admin
                 )

        {:ok, reloaded} =
          Ash.get(Alternera.Accounts.ProxyUser, proxy_user.id, authorize?: false)

        refute reloaded.mock_version == 3
      end)
    end

    test "MCP update_proxy_user CLEARS a pin when disabled (revert to free tier)", %{
      tenant: tenant
    } do
      proxy_user = TestHelpers.create_proxy_user(tenant)

      {:ok, pinned} =
        Ash.update(proxy_user, %{spy_version: 2}, authorize?: false, tenant: tenant.id)

      with_feature_disabled(:compiled_proxy_users, fn ->
        assert {:ok, %{spy_version: nil}} =
                 run_mcp(
                   AdminTools,
                   :update_proxy_user,
                   %{proxy_user_id: pinned.id, clear_version_pins: [:spy]},
                   tenant,
                   :tenant_admin
                 )
      end)
    end

    test "MCP update_proxy_user sets a pin when licensed", %{tenant: tenant} do
      proxy_user = TestHelpers.create_proxy_user(tenant)

      assert {:ok, %{compiled_pipelines_version: 5}} =
               run_mcp(
                 AdminTools,
                 :update_proxy_user,
                 %{proxy_user_id: proxy_user.id, compiled_pipelines_version: 5},
                 tenant,
                 :tenant_admin
               )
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
        Alternera.Testing.Test.Version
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
          Alternera.Testing.Test.Version
          |> Ash.Query.filter(version_source_id == ^test.id)
          |> Ash.read!(authorize?: false, tenant: tenant.id)

        assert length(versions) == 2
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

        {:ok, reloaded} = Ash.get(Alternera.Accounts.Tenant, tenant.id, authorize?: false)
        assert reloaded.http_exchanges_retention == 6
        refute reloaded.websocket_sessions_retention == 9
      end)
    end
  end

  describe "environments (destroy exemption)" do
    test "creating an environment is still blocked when disabled (positive control)", %{
      tenant: tenant
    } do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, tenant, "tenant_admin")

      with_feature_disabled(:environments, fn ->
        assert {:error, %Ash.Error.Forbidden{}} =
                 Environment
                 |> Ash.Changeset.for_create(:create, %{name: "Still blocked"},
                   actor: admin,
                   tenant: tenant.id
                 )
                 |> Ash.create(actor: admin, tenant: tenant.id)
      end)
    end

    test "destroying an environment stays allowed for test_admin when disabled", %{
      tenant: tenant
    } do
      user = TestHelpers.create_user()
      TestHelpers.create_membership(user, tenant, "test_admin")

      {:ok, env} =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "To drop"}, tenant: tenant.id)
        |> Ash.create(authorize?: false, tenant: tenant.id)

      with_feature_disabled(:environments, fn ->
        assert :ok = Ash.destroy(env, action: :destroy, actor: user, tenant: tenant.id)
      end)
    end

    test "destroying an environment is still refused for a log_viewer when disabled", %{
      tenant: tenant
    } do
      viewer = TestHelpers.create_user()
      TestHelpers.create_membership(viewer, tenant, "log_viewer")

      {:ok, env} =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "Stays"}, tenant: tenant.id)
        |> Ash.create(authorize?: false, tenant: tenant.id)

      with_feature_disabled(:environments, fn ->
        assert {:error, %Ash.Error.Forbidden{}} =
                 env
                 |> Ash.Changeset.for_destroy(:destroy, %{}, actor: viewer, tenant: tenant.id)
                 |> Ash.destroy(actor: viewer, tenant: tenant.id)
      end)
    end
  end

  defp create_versioned_test(tenant, user) do
    Alternera.Testing.Test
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
