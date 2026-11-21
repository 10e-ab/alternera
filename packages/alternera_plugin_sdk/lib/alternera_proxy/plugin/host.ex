defmodule AlterneraProxy.Plugin.Host do
  @moduledoc """
  What the plugin SDK asks of the application around it. Resolving a
  template needs two things only the running pipelines know: the tenant's
  variables and the methods the tenant's pipelines allow for a request.
  Reading a body needs the application's in-memory limit. A call out of the
  proxy (`Plugin.Provisional.Outbound`) goes through the application's forward
  side, and a saved output's fingerprint (`Plugin.Provisional.SavedOutput`) is
  keyed with the application's secret. A rate (`Plugin.Provisional.Rate`)
  is counted by the application's counter, and a stamped secret reference
  is shown unstamped by the application's rule (`Outbound.unstamp/1`). A
  response cache step's lookup, single flight and fill
  (`Plugin.Provisional.ResponseCache`) are the application's response
  cache. The credentials a request is
  sent with (`Plugin.Provisional.Credentials`) and the signed-in caller an
  upstream is told of (`Plugin.Provisional.Identity`) are the
  application's. A step's settings checked against the
  flow (`Plugin.Provisional.Checks`) are checked with the application's own
  conditions and cache vocabulary. A map is written as YAML
  (`write_yaml/1`) by the application's writer. The SDK asks
  through this behaviour, so it names no module of the application. The
  application names the implementation under `:host`:

      config :alternera_plugin_sdk, :host, MyApp.PluginHost

  Without one the SDK uses `AlterneraProxy.Plugin.Test.Host`, the stand-in a
  plugin's own tests run on.
  """

  @callback tenant_var_references?(String.t()) :: boolean()
  @callback resolve_tenant_vars!(String.t(), map() | nil, keyword(), (String.t() -> String.t())) ::
              String.t()
  @callback allowed_methods(map()) :: String.t()
  @callback in_memory_hold_max_bytes() :: pos_integer()
  @callback allowed_method_list(map() | nil) :: [String.t()]
  @callback tenant_var_value(:plain | :secret, String.t(), map() | nil, keyword()) ::
              {:ok, String.t()} | {:error, String.t()}
  @callback reveal_secret(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  @callback tenant_var_values(String.t() | nil, %{plain: [String.t()], secret: [String.t()]}) ::
              {%{String.t() => String.t()}, [String.t()]}
  @callback tenant_var_names(String.t() | nil) :: %{plain: [String.t()], secret: [String.t()]}
  @callback read_tenant_vars(String.t(), %{plain: [String.t()], secret: [String.t()]}) ::
              {:ok, %{String.t() => String.t()}} | {:error, [String.t()]} | :unreadable
  @callback tenant_id_for_slug(String.t()) ::
              {:ok, String.t()} | {:error, :not_found | :disabled | :not_started | term()}
  @callback read_timeout_ms(String.t() | nil) :: pos_integer()
  @callback script_cache_max_entries(String.t() | nil) :: pos_integer()
  @callback error_map(term()) :: %{String.t() => term()}
  @callback store_get(String.t(), String.t(), String.t()) ::
              {:ok, map()} | :miss | {:error, atom()}
  @callback store_put(String.t(), String.t(), String.t(), term(), keyword()) ::
              :ok | {:error, atom()}
  @callback store_update(String.t(), String.t(), String.t(), term(), keyword()) ::
              {:ok, term(), %{created: boolean()}} | {:error, atom()}
  @callback store_delete(String.t(), String.t(), String.t(), keyword()) ::
              {:ok, boolean()} | {:error, atom()}
  @callback store_entries(String.t(), String.t(), keyword()) ::
              {:ok, [map()], %{truncated: boolean()}} | {:error, atom()}
  @callback store_valid_name?(term()) :: boolean()
  @callback store_plain?(term()) :: boolean()
  @callback store_secret?(String.t(), String.t()) :: boolean()
  @callback store_invalidate(map(), term(), %{String.t() => String.t()}, keyword()) ::
              {:ok, %{deleted: boolean(), key: String.t()}} | :unresolved | {:error, atom()}
  @callback cache_get(String.t(), term()) :: {:ok, term()} | :miss
  @callback cache_put(String.t(), term(), term(), pos_integer()) :: :ok
  @callback outbound_call(map(), map(), keyword()) ::
              {:ok, map()}
              | {:error, String.t(), String.t()}
              | {:error, String.t(), String.t(), map()}
  @callback unstamp(String.t()) :: String.t()
  @callback body_inspect_max_bytes(String.t() | nil) :: pos_integer() | nil
  @callback recorded_body(map(), :request | :response) ::
              {:ok, binary()} | {:error, :none} | {:error, String.t()}
  @callback fingerprint_key() :: binary()
  @callback saved_body_max_bytes() :: pos_integer()
  @callback max_header_size_bytes() :: pos_integer()
  @callback condition_errors([term()], :request | :response) :: [String.t()]
  @callback cache_settings_errors(map()) :: [String.t()]
  @callback cache_key_reads_body?(term()) :: boolean()
  @callback rate_check(String.t() | nil, String.t(), String.t(), map()) ::
              :ok | {:refuse, pos_integer()}
  @callback authorization(map(), String.t() | nil, String.t() | nil) ::
              {:ok,
               %{
                 value: String.t(),
                 profile: String.t(),
                 directives: map(),
                 outbound_us: non_neg_integer()
               }}
              | {:token_request, String.t()}
              | {:error, String.t()}
              | {:error, String.t(), non_neg_integer()}
  @callback call_authorization(map(), String.t(), keyword()) ::
              {:ok, %{value: String.t(), profile: String.t(), outbound_us: non_neg_integer()}}
              | {:error, String.t()}
              | {:error, String.t(), non_neg_integer()}
  @callback caller_claims(map(), String.t(), pos_integer()) :: {:ok, map()} | :anonymous
  @callback response_cache_look_up(map(), map(), map()) ::
              {:hit, map(), map()}
              | {:fill, term(), map()}
              | {:miss, String.t(), map()}
              | {:bypass, String.t(), map()}
  @callback response_cache_keep(term(), map(), {non_neg_integer() | nil, term()}) ::
              {:keep, {module(), term()}, map()} | {:bypass, String.t(), map()}
  @callback response_cache_give_up(term()) :: :ok
  @callback sign_caller(map(), map()) :: {:ok, String.t()} | {:error, String.t()}
  @callback write_yaml(map()) :: {:ok, String.t()} | {:error, String.t()}

  @doc "Whether `text` holds a tenant variable reference, `{{NAME}}` or `{{secret.NAME}}`."
  @spec tenant_var_references?(String.t()) :: boolean()
  def tenant_var_references?(text), do: impl().tenant_var_references?(text)

  @doc """
  `text` with its tenant variable references resolved against `scope`,
  `literal` applied to the text around them. Raises on a reference that does
  not resolve.
  """
  @spec resolve_tenant_vars!(String.t(), map() | nil, keyword(), (String.t() -> String.t())) ::
          String.t()
  def resolve_tenant_vars!(text, scope, opts, literal),
    do: impl().resolve_tenant_vars!(text, scope, opts, literal)

  @doc "The methods the tenant's pipelines allow for `request`, as an `Allow` header lists them."
  @spec allowed_methods(map()) :: String.t()
  def allowed_methods(request), do: impl().allowed_methods(request)

  @doc "The most bytes of a body the application holds in memory at once."
  @spec in_memory_hold_max_bytes() :: pos_integer()
  def in_memory_hold_max_bytes, do: impl().in_memory_hold_max_bytes()

  @doc """
  The most bytes of a body the tenant's pipelines inspect
  (`body_inspect_max_bytes`), or nil for the application's default. What a
  step keeps of a body for an error (`Plugin.Error.max_body_bytes/1`) is
  bounded by it.
  """
  @spec body_inspect_max_bytes(String.t() | nil) :: pos_integer() | nil
  def body_inspect_max_bytes(tenant_id), do: impl().body_inspect_max_bytes(tenant_id)

  @doc """
  The id of the tenant whose slug is `slug`: `{:ok, id}`; `{:error,
  :not_found}` when no tenant has it; `{:error, :disabled}` when the tenant
  is disabled (its hosts do not start); `{:error, :not_started}` while the
  application cannot read its tenants yet (it starts after the plugin
  packages), no error; or `{:error, reason}` when the read failed, which the
  application logs. A plugin host entry names its tenant by slug
  (`AlterneraProxy.PluginHosts`).
  """
  @spec tenant_id_for_slug(String.t()) ::
          {:ok, String.t()} | {:error, :not_found | :disabled | :not_started | term()}
  def tenant_id_for_slug(slug), do: impl().tenant_id_for_slug(slug)

  @doc """
  `map` as YAML text, as the application writes YAML: `{:ok, text}`, or
  `{:error, reason}` for a map it cannot write. A `Jason.OrderedObject`
  anywhere in `map` is written with its keys in the order it has.
  """
  @spec write_yaml(map()) :: {:ok, String.t()} | {:error, String.t()}
  def write_yaml(map), do: impl().write_yaml(map)

  @doc false
  def impl, do: Application.fetch_env!(:alternera_plugin_sdk, :host)
end
