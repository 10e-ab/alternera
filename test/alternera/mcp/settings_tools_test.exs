defmodule Alternera.Mcp.SettingsToolsTest do
  @moduledoc """
  MCP settings tools for the testing and monitor groups, and the section
  shape of `get_tenant_settings`.

  Same harness as `Alternera.Mcp.ReverseProxyToolsTest`: the tools are
  plain Ash generic actions authorized by `Alternera.Checks.ApiKeyRole`,
  so a plain-map actor carrying the role is enough. The licensing override is
  process-local (`Licensing.put_test_override/2`), so the file stays async.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.Tenant
  alias Alternera.Licensing
  alias Alternera.Mcp.SettingsTools
  alias Alternera.TestHelpers
  alias Ash.Resource.Info

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  defp actor(tenant, role), do: TestHelpers.member_with_key(tenant, role)

  defp run(action, args, tenant, role \\ :tenant_admin) do
    SettingsTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(tenant, role), tenant: tenant.id)
    |> Ash.run_action()
  end

  defp reload(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp with_feature_disabled(feature, fun) do
    base =
      case Application.get_env(:alternera, :features) do
        map when is_map(map) -> map
        list when is_list(list) -> Map.new(list)
        _ -> %{}
      end

    Licensing.put_test_override(:features, Map.put(base, feature, false))

    try do
      fun.()
    after
      Licensing.delete_test_override(:features)
    end
  end

  describe "get_tenant_settings" do
    test "returns one section per Tenant field group, carrying exactly that group's fields", %{
      tenant: tenant
    } do
      assert {:ok, result} = run(:get_tenant_settings, %{}, tenant, :log_viewer)

      for {group, _action, fields} <- Tenant.settings_field_groups() do
        assert Map.has_key?(result, group), "get_tenant_settings has no #{group} section"

        assert Enum.sort(Map.keys(result[group])) == Enum.sort(fields),
               "#{group} section does not carry the group's fields"
      end

      assert result.id == tenant.id
    end
  end

  describe "update_tenant_protocol body_transformations_enabled" do
    test "tenant_admin turns body transformations on", %{tenant: tenant} do
      tenant = TestHelpers.update_tenant_and_sync(tenant, %{body_transformations_enabled: false})
      refute reload(tenant).body_transformations_enabled

      assert {:ok, _} =
               run(:update_tenant_protocol, %{body_transformations_enabled: true}, tenant)

      assert reload(tenant).body_transformations_enabled
    end
  end

  describe "update_tenant_protocol spool_threshold_bytes" do
    test "tenant_admin sets the spool threshold", %{tenant: tenant} do
      assert reload(tenant).spool_threshold_bytes == 1_048_576

      assert {:ok, _} = run(:update_tenant_protocol, %{spool_threshold_bytes: 262_144}, tenant)

      assert reload(tenant).spool_threshold_bytes == 262_144
    end

    test "below 64 KiB is refused", %{tenant: tenant} do
      assert {:error, _} = run(:update_tenant_protocol, %{spool_threshold_bytes: 1024}, tenant)
      assert reload(tenant).spool_threshold_bytes == 1_048_576
    end
  end

  describe "update_tenant_protocol script_cache_max_entries" do
    test "tenant_admin sets the script cache size", %{tenant: tenant} do
      assert reload(tenant).script_cache_max_entries == 256

      assert {:ok, _} = run(:update_tenant_protocol, %{script_cache_max_entries: 1_000}, tenant)

      assert reload(tenant).script_cache_max_entries == 1_000
    end

    test "above 2,048 is refused", %{tenant: tenant} do
      assert {:error, _} =
               run(:update_tenant_protocol, %{script_cache_max_entries: 2_049}, tenant)

      assert reload(tenant).script_cache_max_entries == 256
    end
  end

  describe "update_tenant_protocol pipeline_error_detail" do
    test "tenant_admin sets the pipeline error detail", %{tenant: tenant} do
      assert reload(tenant).pipeline_error_detail == :none

      assert {:ok, _} = run(:update_tenant_protocol, %{pipeline_error_detail: :pipeline}, tenant)

      assert reload(tenant).pipeline_error_detail == :pipeline
    end

    test "a value it does not know is refused", %{tenant: tenant} do
      assert {:error, _} = run(:update_tenant_protocol, %{pipeline_error_detail: :all}, tenant)
      assert reload(tenant).pipeline_error_detail == :none
    end
  end

  describe "update_tenant_tree_views" do
    test "tenant_admin writes the pipeline and Search defaults", %{tenant: tenant} do
      assert {:ok, _} =
               run(
                 :update_tenant_tree_views,
                 %{
                   default_pipeline_organize_by: ["app", "endpoint"],
                   default_search_organize_by: ["host", "status"]
                 },
                 tenant
               )

      reloaded = reload(tenant)
      assert reloaded.default_pipeline_organize_by == ["app", "endpoint"]
      assert reloaded.default_search_organize_by == ["host", "status"]
    end
  end

  describe "update_tenant_testing" do
    test "tenant_admin writes the testing group, staleness knobs included", %{tenant: tenant} do
      assert {:ok, result} =
               run(
                 :update_tenant_testing,
                 %{
                   strip_mock_response_headers: ["x-strip"],
                   default_test_organize_by: ["host"],
                   auto_mock_create_enabled: false,
                   auto_mock_update_enabled: false,
                   auto_mock_delete_enabled: false,
                   ignored_diff_patterns: %{"ignored_paths" => ["$.updated_at"]},
                   assertion_ignored_field_patterns: [%{"path" => "$.created_date"}],
                   staleness_sample_size: 20,
                   staleness_similarity_threshold: 0.9,
                   staleness_window_hours: 48,
                   staleness_check_interval_hours: 8,
                   staleness_max_pending_candidates: 15
                 },
                 tenant
               )

      assert result.id == tenant.id
      reloaded = reload(tenant)

      assert reloaded.strip_mock_response_headers == ["x-strip"]
      assert reloaded.default_test_organize_by == ["host"]
      refute reloaded.auto_mock_create_enabled
      refute reloaded.auto_mock_update_enabled
      refute reloaded.auto_mock_delete_enabled
      assert reloaded.ignored_diff_patterns == %{"ignored_paths" => ["$.updated_at"]}
      assert reloaded.assertion_ignored_field_patterns == [%{"path" => "$.created_date"}]
      assert reloaded.staleness_sample_size == 20
      assert reloaded.staleness_similarity_threshold == 0.9
      assert reloaded.staleness_window_hours == 48
      assert reloaded.staleness_check_interval_hours == 8
      assert reloaded.staleness_max_pending_candidates == 15
    end

    test "strips the staleness knobs when advanced_staleness is not licensed, keeps the rest", %{
      tenant: tenant
    } do
      with_feature_disabled(:advanced_staleness, fn ->
        assert {:ok, _} =
                 run(
                   :update_tenant_testing,
                   %{auto_mock_create_enabled: false, staleness_sample_size: 20},
                   tenant
                 )
      end)

      reloaded = reload(tenant)
      refute reloaded.auto_mock_create_enabled
      # Untouched: the attribute default, not the requested 20.
      assert reloaded.staleness_sample_size == 10
    end

    test "is refused for roles below tenant_admin", %{tenant: tenant} do
      assert {:error, _} =
               run(
                 :update_tenant_testing,
                 %{auto_mock_create_enabled: false},
                 tenant,
                 :developer
               )

      assert reload(tenant).auto_mock_create_enabled
    end
  end

  describe "update_tenant_monitor" do
    test "tenant_admin writes the monitor scan cap", %{tenant: tenant} do
      assert {:ok, result} =
               run(:update_tenant_monitor, %{monitor_max_scan_rows: 250_000}, tenant)

      assert result.id == tenant.id
      assert reload(tenant).monitor_max_scan_rows == 250_000
    end

    test "is refused for roles below tenant_admin", %{tenant: tenant} do
      assert {:error, _} =
               run(:update_tenant_monitor, %{monitor_max_scan_rows: 250_000}, tenant, :log_viewer)

      assert reload(tenant).monitor_max_scan_rows == nil
    end

    test "a tenant_admin key whose user was demoted to log_viewer is refused", %{tenant: tenant} do
      user = TestHelpers.create_user(%{})
      membership = TestHelpers.create_membership(user, tenant, "tenant_admin")
      actor = TestHelpers.with_api_key(user, :tenant_admin)

      membership
      |> Ash.Changeset.for_update(:update, %{role: :log_viewer})
      |> Ash.update!(authorize?: false)

      assert {:error, _} =
               SettingsTools
               |> Ash.ActionInput.for_action(
                 :update_tenant_monitor,
                 %{monitor_max_scan_rows: 250_000},
                 actor: actor,
                 tenant: tenant.id
               )
               |> Ash.run_action()

      assert reload(tenant).monitor_max_scan_rows == nil
    end

    test "a tenant-bound key whose user's membership is disabled is refused", %{tenant: tenant} do
      user = TestHelpers.create_user(%{})
      membership = TestHelpers.create_membership(user, tenant, "tenant_admin")
      actor = TestHelpers.with_api_key(user, :tenant_admin)

      membership
      |> Ash.Changeset.for_update(:update, %{disabled: true})
      |> Ash.update!(authorize?: false)

      assert {:error, _} =
               SettingsTools
               |> Ash.ActionInput.for_action(
                 :update_tenant_monitor,
                 %{monitor_max_scan_rows: 250_000},
                 actor: actor,
                 tenant: tenant.id
               )
               |> Ash.run_action()

      assert reload(tenant).monitor_max_scan_rows == nil
    end
  end

  # An argument left out is "do not touch"; an argument sent as null is a
  # write, but only on an attribute where nil is a state of its own (allows
  # nil AND defaults to nil: "no limit" / "global default").
  describe "null arguments" do
    # A valid non-nil value for every clearable field that the generic 100
    # would not pass validation for.
    @sample_values %{
      correlation_header: "x-correlation-id",
      http2_max_connections_per_host: 5,
      http2_busy_threshold: 0.5,
      http2_fallback_to_http1: true,
      streaming_h1_pool_size: 8,
      cleanup_interval_hours: 24,
      monitor_max_scan_rows: 250_000,
      search_sort_row_threshold: 50_000,
      http1_pool_timeout_ms: 5_000,
      http1_idle_timeout_ms: 30_000,
      http2_idle_timeout_ms: 30_000,
      read_timeout_ms: 30_000,
      upstream_connect_timeout_ms: 5_000,
      store_max_value_bytes: 2_048,
      store_tenant_max_bytes: 2_097_152
    }

    defp clearable_fields(fields) do
      Enum.filter(fields, fn field ->
        match?(%{allow_nil?: true, default: nil}, Info.attribute(Tenant, field))
      end)
    end

    test "null clears every clearable field of every settings tool", %{tenant: tenant} do
      cleared =
        for {group, _action, fields} <- Tenant.settings_field_groups(),
            clearable = clearable_fields(fields),
            clearable != [] do
          tool = :"update_tenant_#{group}"
          values = Map.new(clearable, &{&1, Map.get(@sample_values, &1, 100)})

          assert {:ok, _} = run(tool, values, tenant)
          stored = reload(tenant)

          for {field, value} <- values do
            assert Map.fetch!(stored, field) == value, "#{tool} did not store #{field}"
          end

          assert {:ok, _} = run(tool, Map.new(clearable, &{&1, nil}), tenant)
          reloaded = reload(tenant)

          for field <- clearable do
            assert Map.fetch!(reloaded, field) == nil, "#{tool} did not clear #{field}"
          end

          group
        end

      assert Enum.sort(cleared) ==
               [
                 :connection_quota,
                 :monitor,
                 :pool,
                 :rate_limits,
                 :recording,
                 :retention,
                 :storage,
                 :store
               ]
    end

    test "an argument left out is not touched, a null one next to it is cleared", %{
      tenant: tenant
    } do
      assert {:ok, _} =
               run(
                 :update_tenant_rate_limits,
                 %{rate_limit_http_per_second: 10, rate_limit_http_per_minute: 300},
                 tenant
               )

      assert {:ok, _} =
               run(:update_tenant_rate_limits, %{rate_limit_http_per_second: nil}, tenant)

      reloaded = reload(tenant)
      assert reloaded.rate_limit_http_per_second == nil
      assert reloaded.rate_limit_http_per_minute == 300
    end

    test "null on a field where nil is not a state of its own is ignored", %{tenant: tenant} do
      assert {:ok, _} =
               run(
                 :update_tenant_rate_limits,
                 %{
                   rate_limit_enabled: true,
                   rate_limit_http_per_minute: 300,
                   rate_limit_persist_minute: true
                 },
                 tenant
               )

      assert {:ok, _} =
               run(
                 :update_tenant_rate_limits,
                 %{rate_limit_enabled: nil, rate_limit_persist_minute: nil},
                 tenant
               )

      assert {:ok, _} = run(:update_tenant_basic, %{name: nil}, tenant)

      reloaded = reload(tenant)
      assert reloaded.rate_limit_enabled
      assert reloaded.rate_limit_persist_minute
      assert reloaded.name == tenant.name
    end

    test "a stored rate limit can be removed after the rate_limiting licence lapsed", %{
      tenant: tenant
    } do
      assert {:ok, _} =
               run(
                 :update_tenant_rate_limits,
                 %{rate_limit_enabled: true, rate_limit_http_per_minute: 300},
                 tenant
               )

      with_feature_disabled(:rate_limiting, fn ->
        # Still refused: a move away from the default.
        assert {:error, _} =
                 run(:update_tenant_rate_limits, %{rate_limit_http_per_minute: 600}, tenant)

        assert {:ok, _} =
                 run(
                   :update_tenant_rate_limits,
                   %{rate_limit_enabled: false, rate_limit_http_per_minute: nil},
                   tenant
                 )
      end)

      reloaded = reload(tenant)
      refute reloaded.rate_limit_enabled
      assert reloaded.rate_limit_http_per_minute == nil
    end
  end

  # Disabling a tenant suspends it; this path runs without the resource's
  # policies, so the tool checks for a super admin itself.
  describe "update_tenant_basic and the disabled flag" do
    test "a tenant admin cannot change it", %{tenant: tenant} do
      assert {:error, error} = run(:update_tenant_basic, %{disabled: true}, tenant)
      assert Exception.message(error) =~ "super admin"
      refute reload(tenant).disabled
    end

    test "a super admin's tenant_admin key cannot change it; a super_admin key can", %{
      tenant: tenant
    } do
      super_admin = TestHelpers.create_user(%{is_super_admin: true})
      TestHelpers.create_membership(super_admin, tenant, "tenant_admin")

      as = fn role ->
        SettingsTools
        |> Ash.ActionInput.for_action(:update_tenant_basic, %{disabled: true},
          actor: TestHelpers.with_api_key(super_admin, role),
          tenant: tenant.id
        )
        |> Ash.run_action()
      end

      assert {:error, error} = as.(:tenant_admin)
      assert Exception.message(error) =~ "super admin"
      refute reload(tenant).disabled

      assert {:ok, _} = as.(:super_admin)
      assert reload(tenant).disabled
    end

    test "the name still can be changed", %{tenant: tenant} do
      assert {:ok, _} = run(:update_tenant_basic, %{name: "Renamed"}, tenant)
      assert reload(tenant).name == "Renamed"
    end
  end
end
