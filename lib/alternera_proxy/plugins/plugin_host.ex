defmodule AlterneraProxy.Plugins.PluginHost do
  @moduledoc """
  The proxy's side of `AlterneraProxy.Plugin.Host`: tenant variables from
  `Pipelines.TenantVars`, allowed methods from `Pipelines.AllowedMethods`, the
  in-memory limit from `Settings.Defaults`, the reads of
  `Plugin.Provisional.Reads`, the caches of `Pipelines.PluginCache`, a step's
  call out through `Pipelines.OutboundCall`, a recorded body through
  `Proxy.RecordedBody`, and the saved-output fingerprint key and copy limit of
  `Pipelines.SavedStepOutputs` and `Pipelines.ExchangeSnapshot`, and a
  step's flow checks with `Pipelines.FlowCheck`'s conditions and cache
  settings and `Store.CacheKey`, a step's rate on
  `Proxy.CallerLimits.Rate`, a stamped secret reference unstamped by
  `Pipelines.WireSecrets`, the tenant's `body_inspect_max_bytes`, a request's credentials from the tenant's auth
  profiles (`PluginHost.Credentials`) and the signed-in caller's assertion
  (`PluginHost.Identity`). It sits in the Plugins boundary, which reaches
  the auth profiles of `Testing`.
  """

  @behaviour AlterneraProxy.Plugin.Host

  alias AlterneraProxy.Pipelines.AllowedMethods
  alias AlterneraProxy.Pipelines.ExchangeSnapshot
  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.OutboundCall
  alias AlterneraProxy.Pipelines.PluginCache
  alias AlterneraProxy.Pipelines.PluginStore
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Pipelines.SavedStepOutputs
  alias AlterneraProxy.Pipelines.Store.CacheKey
  alias AlterneraProxy.Pipelines.TenantVars
  alias AlterneraProxy.Pipelines.WireSecrets
  alias AlterneraProxy.Plugins.PluginHost.Credentials
  alias AlterneraProxy.Plugins.PluginHost.Identity
  alias AlterneraProxy.Proxy.CallerLimits.Rate
  alias AlterneraProxy.Proxy.RecordedBody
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

  @impl true
  defdelegate store_get(tenant, name, key), to: PluginStore, as: :get

  @impl true
  defdelegate store_put(tenant, name, key, value, opts), to: PluginStore, as: :put

  @impl true
  defdelegate store_update(tenant, name, key, mode, opts), to: PluginStore, as: :update

  @impl true
  defdelegate store_delete(tenant, name, key, opts), to: PluginStore, as: :delete

  @impl true
  defdelegate store_entries(tenant, name, opts), to: PluginStore, as: :entries

  @impl true
  defdelegate store_valid_name?(name), to: PluginStore, as: :valid_name?

  @impl true
  defdelegate store_plain?(value), to: PluginStore, as: :plain?

  @impl true
  defdelegate store_secret?(tenant, name), to: PluginStore, as: :secret?

  @impl true
  defdelegate store_invalidate(context, target, inputs, opts), to: PluginStore, as: :invalidate

  @impl true
  defdelegate cache_get(name, key), to: PluginCache, as: :get

  @impl true
  defdelegate cache_put(name, key, value, max_entries), to: PluginCache, as: :put

  @impl true
  defdelegate outbound_call(request, context, opts), to: OutboundCall, as: :request

  # A step's rate (`Plugin.Provisional.Rate`), on the counter a usage
  # plan's rate uses, keyed apart under the tenant and the step's bucket.
  @impl true
  def rate_check(tenant_id, bucket, key, rate) do
    case Rate.check({tenant_id, bucket, key}, rate, Rate.now()) do
      {:ok, _state} -> :ok
      {:refuse, retry_ms, _state} -> {:refuse, retry_ms}
    end
  end

  @impl true
  defdelegate authorization(context, target_url, request_url), to: Credentials

  @impl true
  defdelegate call_authorization(context, url, opts), to: Credentials, as: :for_call

  @impl true
  defdelegate unstamp(text), to: WireSecrets

  @impl true
  def body_inspect_max_bytes(nil), do: nil
  def body_inspect_max_bytes(tenant_id), do: Settings.get_body_inspect_max_bytes(tenant_id)

  @impl true
  defdelegate caller_claims(context, audience, lifetime_seconds), to: Identity

  @impl true
  defdelegate sign_caller(context, claims), to: Identity

  @impl true
  def recorded_body(exchange, side) do
    case RecordedBody.read(exchange, side) do
      {:ok, body} -> {:ok, body}
      {:error, :none} -> {:error, :none}
      {:error, reason} -> {:error, RecordedBody.describe(reason)}
    end
  end

  @impl true
  defdelegate fingerprint_key, to: SavedStepOutputs

  @impl true
  defdelegate saved_body_max_bytes, to: ExchangeSnapshot, as: :max_body_size

  @impl true
  defdelegate condition_errors(conditions, side), to: FlowCheck, as: :condition_list_errors

  @impl true
  defdelegate cache_settings_errors(settings), to: FlowCheck

  @impl true
  defdelegate cache_key_reads_body?(key), to: CacheKey, as: :reads_body?
end
