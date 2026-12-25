defmodule Alternera.Mcp.DeveloperRoleToolsTest do
  @moduledoc """
  Which MCP write tools a developer's key may call, as the records' own
  policies have it: a developer writes pipelines and what belongs to them
  (releases, recipes, schemas, triggers, stores, API definitions and their
  examples, plugin tools), systems, requests and the links of work; a
  tenant admin alone writes people, auth profiles, release control and the
  tenant's settings. A log viewer writes none of them.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Mcp
  alias Alternera.TestHelpers

  @developer_writes [
    {Mcp.PipelinesTools,
     [
       :create_pipeline_release,
       :activate_pipeline_release,
       :promote_pipeline_release,
       :roll_back_pipeline_release,
       :discard_pipeline_release,
       :create_pipeline,
       :create_pipeline_from_exchange,
       :update_pipeline,
       :save_pipeline_text,
       :save_recipe,
       :delete_recipe,
       :delete_pipeline,
       :compile_pipelines,
       :activate_compiled_pipelines,
       :deactivate_compiled_pipelines,
       :run_pipeline_step,
       :forget_pipeline_step_output,
       :use_recorded_pipeline_call
     ]},
    {Mcp.PipelineRefactorTools, [:save_pipeline_changes]},
    {Mcp.SchemaTools, [:save_schema, :delete_schema]},
    {Mcp.TriggerTools,
     [:save_pipeline_trigger, :delete_pipeline_trigger, :run_pipeline_trigger_now]},
    {Mcp.StoreTools, [:delete_store_entry, :clear_store, :update_store_config]},
    {Mcp.ApiDefinitionTools,
     [
       :save_api_definition,
       :import_api_definition,
       :add_pipeline_to_api_definition,
       :apply_api_definition_drift_fixes,
       :release_api_definition,
       :make_api_definition_version_active,
       :delete_api_definition
     ]},
    {Mcp.ApiExampleTools, [:save_api_example, :delete_api_example]},
    {Mcp.SystemTools,
     [
       :create_system,
       :update_system,
       :delete_system,
       :add_system_endpoint,
       :update_system_endpoint,
       :delete_system_endpoint,
       :dismiss_hosts,
       :restore_hosts
     ]},
    {Mcp.PeopleTools, [:set_person_part]},
    {Mcp.IntakeTools,
     [
       :save_request_type,
       :archive_request_type,
       :copy_request_type,
       :change_request_status,
       :assign_request,
       :link_request,
       :unlink_request
     ]},
    {Mcp.VersionTools, [:import_apply]}
  ]

  @tenant_admin_writes [
    {Mcp.PipelinesTools, [:set_pipeline_release_control]},
    {Mcp.PeopleTools, [:create_person, :update_person, :delete_person]},
    {Mcp.AdminTools,
     [
       :create_auth_profile,
       :update_auth_profile,
       :set_auth_profile_token,
       :delete_auth_profile,
       :create_client,
       :add_tenant_member,
       :create_trusted_issuer,
       :rotate_token_signing_key
     ]},
    {Mcp.SettingsTools, [:update_tenant_basic, :update_tenant_store]},
    {Mcp.ReverseProxyTools, [:create_reverse_site]},
    {Mcp.UsagePlanTools, [:create_usage_plan]}
  ]

  setup do
    tenant = TestHelpers.create_tenant()

    {:ok,
     tenant: tenant,
     admin: TestHelpers.member_with_key(tenant, :tenant_admin),
     developer: TestHelpers.member_with_key(tenant, :developer),
     viewer: TestHelpers.member_with_key(tenant, :log_viewer)}
  end

  defp may?(resource, action, actor, tenant),
    do: Ash.can?({resource, action}, actor, tenant: tenant.id)

  defp refused(tools, actor, tenant) do
    for {resource, actions} <- tools,
        action <- actions,
        not may?(resource, action, actor, tenant),
        do: {resource, action}
  end

  defp allowed(tools, actor, tenant) do
    for {resource, actions} <- tools,
        action <- actions,
        may?(resource, action, actor, tenant),
        do: {resource, action}
  end

  test "a developer's key may call the pipeline, system and request write tools", ctx do
    assert refused(@developer_writes, ctx.developer, ctx.tenant) == []
    assert refused(@developer_writes, ctx.admin, ctx.tenant) == []
  end

  test "a log viewer's key may call none of them", ctx do
    assert allowed(@developer_writes ++ @tenant_admin_writes, ctx.viewer, ctx.tenant) == []
  end

  test "a developer's key is refused the tenant admin's write tools", ctx do
    assert allowed(@tenant_admin_writes, ctx.developer, ctx.tenant) == []
    assert refused(@tenant_admin_writes, ctx.admin, ctx.tenant) == []
  end

  # A plugin's `:editing` and `:card` tools change a pipeline's steps.
  test "a developer's key may call the plugins' editing tools", ctx do
    alias Alternera.Pipelines.PluginTools, as: Specs

    for name <- Specs.names(:editing) ++ Specs.names(:card) do
      assert may?(Mcp.PluginTools, name, ctx.developer, ctx.tenant), "#{name} refused"
      refute may?(Mcp.PluginTools, name, ctx.viewer, ctx.tenant), "#{name} allowed"
    end
  end

  # A key of the developer role held by a user who is a log viewer in the
  # tenant writes nothing: the lower of the two counts.
  test "a developer key of a log viewer is refused", ctx do
    actor = TestHelpers.member_with_key(ctx.tenant, :log_viewer, :developer)
    assert allowed(@developer_writes, actor, ctx.tenant) == []
  end
end
