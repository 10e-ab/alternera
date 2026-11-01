defmodule AlterneraProxy.SettingsCache.Hooks do
  @moduledoc """
  What `SettingsCache` asks of the parts above it: the contract, and the calls
  that go to it.

  `SettingsCache` sits in the Kernel, which depends on nothing, while a
  tenant's settings hold its active certificate and decide what its pooled
  upstream connections are verified against. This module references neither
  `SSL` nor `Proxy`. Each call goes to the implementation `config/config.exs`
  names under `:settings_cache_hooks`
  (`AlterneraProxy.Application.SettingsCacheHooks`), looked up when the hook
  runs.

  The hooks keep the failure handling of the code that calls them: an error
  from `c:active_certificate/1` and an exit from `c:retire_upstream_pools/1`
  reach `SettingsCache`, which logs them.
  """

  @doc """
  The tenant's active certificate, `nil` when it has none, which is the normal
  state for most tenants.
  """
  @callback active_certificate(tenant_id :: String.t()) ::
              {:ok, %{required(:id) => String.t(), optional(atom()) => term()} | nil}
              | {:error, term()}

  @doc "Retires the tenant's pools: what their connections were verified against has changed."
  @callback retire_upstream_pools(tenant_id :: String.t()) :: {:ok, term()}

  @doc "See `c:active_certificate/1`."
  def active_certificate(tenant_id), do: impl().active_certificate(tenant_id)

  @doc "See `c:retire_upstream_pools/1`."
  def retire_upstream_pools(tenant_id), do: impl().retire_upstream_pools(tenant_id)

  defp impl, do: Application.fetch_env!(:alternera_proxy, :settings_cache_hooks)
end
