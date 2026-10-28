defmodule AlterneraProxy.Accounts.TenantDefaultsTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings.Defaults

  describe "tenant creation with defaults" do
    test "new tenant gets default ignored_hosts" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant"})
        |> Ash.create(authorize?: false)

      defaults = Defaults.ignored_hosts()

      # Should have the default ignored_hosts
      assert tenant.ignored_hosts == defaults
      assert tenant.ignored_hosts != []

      # Verify some key domains
      assert "login.microsoftonline.com" in tenant.ignored_hosts
      assert "appleid.apple.com" in tenant.ignored_hosts
      assert "accounts.google.com" in tenant.ignored_hosts
    end

    test "new tenant organizes its test list by host and method" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant"})
        |> Ash.create(authorize?: false)

      # Every test built from an exchange carries these two labels, so the tree
      # view groups out of the box instead of opening as one flat list.
      assert tenant.default_test_organize_by == ["host", "path", "method"]
    end

    test "new tenant leaves the pipeline and Search trees on their built-in grouping" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant"})
        |> Ash.create(authorize?: false)

      assert tenant.default_pipeline_organize_by == []
      assert tenant.default_search_organize_by == []
    end

    test "new tenant gets default mask_headers" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant"})
        |> Ash.create(authorize?: false)

      defaults = Defaults.mask_headers()

      assert tenant.mask_headers == defaults
      assert "authorization" in tenant.mask_headers
      assert "cookie" in tenant.mask_headers
    end

    test "new tenant gets default mask_query_params" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant"})
        |> Ash.create(authorize?: false)

      defaults = Defaults.mask_query_params()

      assert tenant.mask_query_params == defaults
      assert "token" in tenant.mask_query_params
      assert "password" in tenant.mask_query_params
    end

    test "new tenant gets default retention settings" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant"})
        |> Ash.create(authorize?: false)

      assert tenant.http_exchanges_retention == Defaults.retention_default()

      assert tenant.websocket_sessions_retention ==
               Defaults.websocket_retention_default()

      assert tenant.certificate_errors_retention ==
               Defaults.certificate_errors_retention_default()

      assert tenant.passthrough_stats_retention ==
               Defaults.passthrough_stats_retention_default()

      assert tenant.pipeline_executions_retention ==
               Defaults.pipeline_executions_retention_default()
    end

    test "new tenant gets default recording_mode" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant"})
        |> Ash.create(authorize?: false)

      assert tenant.recording_mode == Defaults.get(:recording_mode)
      assert tenant.recording_mode == :record_all
    end

    test "new tenant gets default outbound_protocol_preference" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant"})
        |> Ash.create(authorize?: false)

      assert tenant.outbound_protocol_preference == Defaults.get(:outbound_protocol_preference)
      assert tenant.outbound_protocol_preference == :http1
    end

    test "explicitly provided values override defaults" do
      custom_ignored_hosts = ["example.com", "test.com"]

      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Custom Tenant",
          ignored_hosts: custom_ignored_hosts
        })
        |> Ash.create(authorize?: false)

      # Should use the custom value, not the default
      assert tenant.ignored_hosts == custom_ignored_hosts
      refute tenant.ignored_hosts == Defaults.ignored_hosts()
    end

    test "partial override only affects specified fields" do
      custom_mask_headers = ["x-custom-header"]

      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Partial Override Tenant",
          mask_headers: custom_mask_headers
        })
        |> Ash.create(authorize?: false)

      # Custom value for mask_headers
      assert tenant.mask_headers == custom_mask_headers

      # But defaults for other fields
      assert tenant.ignored_hosts == Defaults.ignored_hosts()
      assert tenant.mask_query_params == Defaults.mask_query_params()
    end

    test "empty list can override default list" do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Empty List Tenant",
          ignored_hosts: []
        })
        |> Ash.create(authorize?: false)

      # Explicitly set to empty list, should not use defaults
      assert tenant.ignored_hosts == []
      refute tenant.ignored_hosts == Defaults.ignored_hosts()
    end
  end
end
