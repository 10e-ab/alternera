defmodule AlterneraProxy.Plugin.Host do
  @moduledoc """
  What the plugin SDK asks of the application around it. Resolving a
  template needs two things only the running pipelines know: the tenant's
  variables and the methods the tenant's pipelines allow for a request. The
  SDK calls them through this behaviour, so it names no `Pipelines` module.
  `config/config.exs` names the implementation under `:plugin_host`.
  """

  @callback tenant_var_references?(String.t()) :: boolean()
  @callback resolve_tenant_vars!(String.t(), map() | nil, keyword(), (String.t() -> String.t())) ::
              String.t()
  @callback allowed_methods(map()) :: String.t()

  @doc "Whether `text` holds a tenant variable reference, `{{NAME}}` or `{{secret.NAME}}`."
  @spec tenant_var_references?(String.t()) :: boolean()
  def tenant_var_references?(text), do: impl().tenant_var_references?(text)

  @doc """
  `text` with its tenant variable references resolved against `scope`,
  `literal` applied to the text around them. Raises
  `Pipelines.UnresolvedVariableError` on a reference that does not resolve.
  """
  @spec resolve_tenant_vars!(String.t(), map() | nil, keyword(), (String.t() -> String.t())) ::
          String.t()
  def resolve_tenant_vars!(text, scope, opts, literal),
    do: impl().resolve_tenant_vars!(text, scope, opts, literal)

  @doc "The methods the tenant's pipelines allow for `request`, as an `Allow` header lists them."
  @spec allowed_methods(map()) :: String.t()
  def allowed_methods(request), do: impl().allowed_methods(request)

  defp impl, do: Application.fetch_env!(:alternera_proxy, :plugin_host)
end
