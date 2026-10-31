defmodule AlterneraProxy.Pipelines.PluginHost do
  @moduledoc """
  The pipelines' side of `AlterneraProxy.Plugin.Host`: tenant variables from
  `Pipelines.TenantVars`, allowed methods from `Pipelines.AllowedMethods`.
  """

  @behaviour AlterneraProxy.Plugin.Host

  alias AlterneraProxy.Pipelines.AllowedMethods
  alias AlterneraProxy.Pipelines.TenantVars

  @impl true
  defdelegate tenant_var_references?(text), to: TenantVars, as: :references?

  @impl true
  defdelegate resolve_tenant_vars!(text, scope, opts, literal), to: TenantVars, as: :resolve!

  @impl true
  def allowed_methods(request),
    do: request |> AllowedMethods.for_request() |> AllowedMethods.header_value()
end
