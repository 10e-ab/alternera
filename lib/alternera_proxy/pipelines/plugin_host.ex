defmodule AlterneraProxy.Pipelines.PluginHost do
  @moduledoc """
  The pipelines' side of `AlterneraProxy.Plugin.Host`: tenant variables from
  `Pipelines.TenantVars`, allowed methods from `Pipelines.AllowedMethods`, the
  in-memory limit from `Settings.Defaults`.
  """

  @behaviour AlterneraProxy.Plugin.Host

  alias AlterneraProxy.Pipelines.AllowedMethods
  alias AlterneraProxy.Pipelines.TenantVars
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
end
