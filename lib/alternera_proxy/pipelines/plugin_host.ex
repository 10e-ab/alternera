defmodule AlterneraProxy.Pipelines.PluginHost do
  @moduledoc """
  The pipelines' side of `AlterneraProxy.Plugin.Host`: tenant variables from
  `Pipelines.TenantVars`, allowed methods from `Pipelines.AllowedMethods`, the
  in-memory limit from `Settings.Defaults`, and the reads of
  `Plugin.Provisional.Reads`.
  """

  @behaviour AlterneraProxy.Plugin.Host

  alias AlterneraProxy.Pipelines.AllowedMethods
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Pipelines.TenantVars
  alias AlterneraProxy.Settings
  alias AlterneraProxy.Settings.Defaults

  @impl true
  defdelegate tenant_var_references?(text), to: TenantVars, as: :references?

  @impl true
  defdelegate resolve_tenant_vars!(text, scope, opts, literal), to: TenantVars, as: :resolve!

  @impl true
  def allowed_methods(request),
    do: request |> AllowedMethods.for_request() |> AllowedMethods.header_value()

  @impl true
  defdelegate in_memory_hold_max_bytes, to: Defaults

  @impl true
  defdelegate allowed_method_list(request), to: AllowedMethods, as: :for_request

  @impl true
  defdelegate tenant_var_value(kind, name, scope, opts), to: TenantVars, as: :value

  @impl true
  def read_timeout_ms(nil), do: Defaults.pool_defaults()[:read_timeout_ms]
  def read_timeout_ms(tenant_id), do: Settings.get_pool_setting(tenant_id, :read_timeout_ms)

  @impl true
  def script_cache_max_entries(nil), do: Defaults.script_cache_max_entries()
  def script_cache_max_entries(tenant_id), do: Settings.get_script_cache_max_entries(tenant_id)

  @impl true
  defdelegate error_map(error), to: Error, as: :to_map
end
