defmodule ReactiveProxy.Mcp.SettingsToolsTest do
  @moduledoc """
  MCP settings tools for the testing and monitor groups, and the section
  shape of `get_tenant_settings`.

  Same harness as `ReactiveProxy.Mcp.ReverseProxyToolsTest`: the tools are
  plain Ash generic actions authorized by `ReactiveProxy.Checks.ApiKeyRole`,
  so a plain-map actor carrying the role is enough. The licensing override is
  process-local (`Licensing.put_test_override/2`), so the file stays async.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Mcp.SettingsTools
  alias ReactiveProxy.TestHelpers

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  defp actor(role), do: %{__metadata__: %{api_key: %{role: role}}}

  defp run(action, args, tenant, role \\ :tenant_admin) do
    SettingsTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(role), tenant: tenant.id)
    |> Ash.run_action()
  end

  defp reload(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp with_feature_disabled(feature, fun) do
    base =
      case Application.get_env(:reactive_proxy, :features) do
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
                 :test_admin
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
  end
end
