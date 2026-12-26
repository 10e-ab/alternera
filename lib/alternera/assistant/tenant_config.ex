defmodule Alternera.Assistant.TenantConfig do
  @moduledoc """
  A tenant's assistant settings (`Alternera.Assistant.TenantSettings`)
  as the rest of the assistant reads them, and their one write path.

  `get/1` answers `t:t/0` with the defaults filled in, from a
  `Alternera.RecordCache` entry that lives 30 seconds:
  the layout asks on every render whether to show the sidebar, so it must
  not read the database each time. A save on this node drops the entry at
  once; another node sees it when its entry expires. A read error is
  logged, answers the defaults with the tenant switched off, and is not
  cached.

  The API keys are never in `t:t/0` (`api_key/2` decrypts one on each call
  and nothing caches it).

  ## An OpenAI-compatible address

  A tenant admin's base URL is a host the proxy will connect to, so it gets
  the check a reverse site's upstream gets
  (`Alternera.SsrfProtection.resolve_reverse_upstream/3`): the
  installation's SSRF allowlist admits loopback and private hosts, and a
  link-local or metadata address is refused whatever the list says.
  `put/3` refuses an address that is refused as written; a name is looked up
  when it is called (`Assistant.Backends.api_config/2`), which dials the
  address it checked. Only IPv4 addresses are dialed, as for a reverse
  site's upstream, so an IPv6 address is refused when saved (`:ipv6`) and a
  name with no IPv4 address when called (`:no_address`).
  """

  require Logger

  alias Alternera.Assistant.Agent.OpenaiApi
  alias Alternera.Assistant.AutoApprove
  alias Alternera.Assistant.TenantSettings
  alias Alternera.RecordCache
  alias Alternera.SsrfProtection
  alias Alternera.Vault

  @ttl_ms 30_000

  @api_backends ~w(anthropic_api openai_api)

  # backend id => {encrypted column, new-key argument, clear argument}
  @api_keys %{
    "anthropic_api" =>
      {:anthropic_api_key_encrypted, :anthropic_api_key, :clear_anthropic_api_key},
    "openai_api" => {:openai_api_key_encrypted, :openai_api_key, :clear_openai_api_key}
  }

  # The keys a tenant's backend config may hold; anything else is dropped
  # on save, so an installation-only key (a program path) never lands here.
  @backend_keys %{
    "anthropic_api" =>
      ~w(enabled model models image_models pdf_models effort tools prompt_caching suggest_next),
    "openai_api" =>
      ~w(enabled model models image_models pdf_models effort tools base_url context_window suggest_next)
  }

  @type users :: :everyone | :tenant_admins | :chosen

  @type t :: %{
          enabled: boolean(),
          users: users(),
          backends: %{String.t() => map()},
          default_backend: String.t() | nil,
          pipeline_suggestions: boolean(),
          auto_approve: [atom()],
          notes: String.t() | nil,
          anthropic_api_key_set?: boolean(),
          openai_api_key_set?: boolean()
        }

  @defaults %{
    enabled: true,
    users: :everyone,
    backends: %{},
    default_backend: nil,
    pipeline_suggestions: true,
    auto_approve: [:writes, :deletes, :settings, :trust, :outbound],
    notes: nil,
    anthropic_api_key_set?: false,
    openai_api_key_set?: false
  }

  @doc "The settings a tenant without a row has."
  @spec defaults() :: t()
  def defaults, do: @defaults

  @doc "The most bytes a tenant's notes may hold (`TenantSettings.notes_max_bytes/0`)."
  @spec notes_max_bytes() :: pos_integer()
  defdelegate notes_max_bytes, to: TenantSettings

  @doc "The API backends a tenant may configure, in the UI's order."
  @spec api_backends() :: [String.t()]
  def api_backends, do: @api_backends

  @doc "The settings of `tenant_id`, defaults filled in; see the moduledoc."
  @spec get(String.t() | nil) :: t()
  def get(nil), do: %{@defaults | enabled: false}

  def get(tenant_id) when is_binary(tenant_id) do
    case RecordCache.get(cache_key(tenant_id)) do
      {:ok, settings} ->
        settings

      :miss ->
        case fetch_settings(tenant_id) do
          {:ok, settings} ->
            RecordCache.put(cache_key(tenant_id), settings, @ttl_ms)

          :error ->
            %{@defaults | enabled: false}
        end
    end
  end

  @doc "The tenant's config of API backend `id` (string keys), `%{}` when unset."
  @spec backend(String.t() | nil, String.t()) :: map()
  def backend(tenant_id, id), do: Map.get(get(tenant_id).backends, id) || %{}

  @doc """
  The tenant's stored API key of `backend`, decrypted, or nil (none stored,
  or it does not decrypt: logged). Read on every call and never logged.
  """
  @spec api_key(String.t() | nil, String.t()) :: String.t() | nil
  def api_key(nil, _backend), do: nil

  def api_key(tenant_id, backend) do
    with {:ok, {column, _arg, _clear}} <- Map.fetch(@api_keys, backend),
         {:ok, %TenantSettings{} = row} <- read_row(tenant_id),
         ciphertext when is_binary(ciphertext) <- Map.get(row, column) do
      case Vault.safe_decrypt(ciphertext) do
        {:ok, key} ->
          key

        {:error, reason} ->
          Logger.error(
            "[Assistant] failed to decrypt tenant #{tenant_id}'s #{backend} API key: #{inspect(reason)}"
          )

          nil
      end
    else
      _ -> nil
    end
  end

  @doc """
  Saves `params` for `tenant_id`, acting as `actor`: `:enabled`, `:users`,
  `:backends` (backend id => config, replacing the stored map; keys other
  than a backend's own are dropped), `:default_backend` (blank: none),
  `:pipeline_suggestions` (the Text layout's Suggest, `Assistant.Completion`),
  `:auto_approve` (the card groups members may let run without a card,
  `Assistant.AutoApprove`; unknown values dropped),
  `:notes` (appended to the assistant's system prompt; blank: none; at most
  `notes_max_bytes/0` bytes), and
  per API backend a new key (`:anthropic_api_key`, `:openai_api_key`; blank
  keeps the stored one) or a clear (`:clear_anthropic_api_key`,
  `:clear_openai_api_key`). Atom or string keys; a field left out keeps its
  stored value. The resource's policies decide whether `actor` may (a
  tenant admin of the tenant, or a super admin).

  A field left out is filled from the stored row, read afresh rather than
  from the cache, so a save on one node never writes back another node's
  older value.

  A stored OpenAI-compatible key is sent only to the address it was entered
  for: a save that moves the base URL to another host (scheme, host or
  port) must type the key again or remove it, or it is refused with
  `{:error, {:openai_api_key, :reenter}}`. The keys are write-only, and
  without this a changed address would hand the stored key to whatever
  server it names.

  Returns `{:ok, t()}`, `{:error, {:base_url, reason}}` for an
  OpenAI-compatible address that is refused, or `{:error, term()}`; every
  error is logged.
  """
  @spec put(String.t(), map(), term()) :: {:ok, t()} | {:error, term()}
  def put(tenant_id, params, actor) when is_binary(tenant_id) and is_map(params) do
    case fetch_settings(tenant_id) do
      {:ok, current} -> do_put(tenant_id, params, actor, current)
      :error -> {:error, :not_read}
    end
  end

  defp do_put(tenant_id, params, actor, current) do
    backends = clean_backends(fetch(params, :backends, current.backends))

    action_params =
      %{
        enabled: fetch(params, :enabled, current.enabled),
        users: fetch(params, :users, current.users),
        backends: backends,
        default_backend: blank_to_nil(fetch(params, :default_backend, current.default_backend)),
        pipeline_suggestions:
          fetch(params, :pipeline_suggestions, current.pipeline_suggestions) == true,
        auto_approve: AutoApprove.clean(fetch(params, :auto_approve, current.auto_approve)),
        notes: blank_to_nil(fetch(params, :notes, current.notes))
      }
      |> Map.merge(key_params(params))

    upsert_fields =
      [
        :enabled,
        :users,
        :backends,
        :default_backend,
        :pipeline_suggestions,
        :auto_approve,
        :notes
      ] ++
        key_columns(action_params)

    with :ok <- check_base_url(get_in(backends, ["openai_api", "base_url"])),
         :ok <- check_key_follows(current, backends, action_params),
         {:ok, row} <-
           TenantSettings.put(action_params,
             actor: actor,
             tenant: tenant_id,
             upsert_fields: upsert_fields
           ) do
      RecordCache.delete(cache_key(tenant_id))
      Alternera.Assistant.Access.invalidate()

      # Open pages show or drop the assistant (`AlterneraWeb.FeatureGate`).
      if row.enabled != current.enabled,
        do: Alternera.TenantFeatures.broadcast(tenant_id, :assistant, row.enabled)

      {:ok, from_row(row)}
    else
      {:error, error} = result ->
        Logger.error(
          "[Assistant] tenant #{tenant_id}'s assistant settings not saved: #{inspect(error)}"
        )

        result
    end
  end

  @doc """
  The check a tenant's OpenAI-compatible address gets when it is saved, and
  the tenant's Assistant card as it is typed: `:ok` for none or one the
  reverse-upstream rules admit as written, `{:error, {:base_url, reason}}`
  otherwise (`:invalid` for anything but an http(s) URL with a host,
  `:ipv6` for an IPv6 address). A name passes and is checked when it is
  called.
  """
  @spec check_base_url(String.t() | nil) :: :ok | {:error, {:base_url, term()}}
  def check_base_url(url) do
    case blank_to_nil(url) do
      nil ->
        :ok

      url ->
        # URI drops the brackets of an IPv6 host.
        with {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] <-
               URI.new(url),
             true <- is_binary(host) and host != "",
             {:error, _not_ipv6} <- :inet.parse_ipv6strict_address(String.to_charlist(host)) do
          case SsrfProtection.check_reverse_upstream_literal(host,
                 allowlist: SsrfProtection.allowlist()
               ) do
            :ok -> :ok
            {:error, reason} -> {:error, {:base_url, reason}}
          end
        else
          {:ok, _ipv6} -> {:error, {:base_url, :ipv6}}
          _ -> {:error, {:base_url, :invalid}}
        end
    end
  end

  # A stored OpenAI-compatible key may not follow its base URL to another
  # host unless the save types a new key or removes it; see `put/3`.
  defp check_key_follows(current, backends, action_params) do
    moved? =
      endpoint_moved?(
        get_in(current.backends, ["openai_api", "base_url"]),
        get_in(backends, ["openai_api", "base_url"])
      )

    if moved? and current.openai_api_key_set? and not present?(action_params.openai_api_key) and
         not action_params.clear_openai_api_key,
       do: {:error, {:openai_api_key, :reenter}},
       else: :ok
  end

  @doc """
  Whether two OpenAI-compatible base URLs name different servers (scheme,
  host or port; blank is the default address). A stored key follows its
  address only to the same server: `put/3` refuses a save that moves it,
  and `Backends.fetch_models/3` an unsaved address that would.
  """
  @spec endpoint_moved?(String.t() | nil, String.t() | nil) :: boolean()
  def endpoint_moved?(saved_url, new_url), do: endpoint(saved_url) != endpoint(new_url)

  defp endpoint(url) do
    case URI.new(blank_to_nil(url) || OpenaiApi.default_base_url()) do
      {:ok, %URI{scheme: scheme, host: host, port: port}} -> {scheme, host, port}
      {:error, _part} -> url
    end
  end

  @doc "Drops the cached settings of `tenant_id` on this node."
  @spec invalidate(String.t()) :: :ok
  def invalidate(tenant_id), do: RecordCache.delete(cache_key(tenant_id))

  defp cache_key(tenant_id), do: {:assistant_tenant_config, tenant_id}

  defp fetch_settings(tenant_id) do
    case read_row(tenant_id) do
      {:ok, nil} -> {:ok, @defaults}
      {:ok, row} -> {:ok, from_row(row)}
      :error -> :error
    end
  end

  defp read_row(tenant_id) do
    case TenantSettings.for_tenant(
           tenant: tenant_id,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, row} ->
        {:ok, row}

      {:error, error} ->
        Logger.error(
          "[Assistant] failed to read tenant #{tenant_id}'s assistant settings: #{inspect(error)}"
        )

        :error
    end
  end

  defp from_row(row) do
    %{
      enabled: row.enabled,
      users: row.users,
      backends: row.backends || %{},
      default_backend: row.default_backend,
      pipeline_suggestions: row.pipeline_suggestions != false,
      auto_approve: AutoApprove.clean(row.auto_approve),
      notes: row.notes,
      anthropic_api_key_set?: not is_nil(row.anthropic_api_key_encrypted),
      openai_api_key_set?: not is_nil(row.openai_api_key_encrypted)
    }
  end

  defp clean_backends(backends) when is_map(backends) do
    for {id, keys} <- @backend_keys,
        config = Map.get(backends, id),
        is_map(config),
        into: %{} do
      {id, Map.take(stringify(config), keys)}
    end
  end

  defp clean_backends(_backends), do: %{}

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp key_params(params) do
    Enum.reduce(@api_keys, %{}, fn {_backend, {_column, arg, clear}}, acc ->
      acc
      |> Map.put(arg, fetch(params, arg, nil))
      |> Map.put(clear, fetch(params, clear, false) in [true, "true"])
    end)
  end

  # Only the key columns this save sets or clears are upserted, so a save
  # that leaves a key alone keeps the stored ciphertext.
  defp key_columns(action_params) do
    for {_backend, {column, arg, clear}} <- @api_keys,
        Map.get(action_params, clear) == true or present?(Map.get(action_params, arg)),
        do: column
  end

  defp fetch(params, key, default) do
    case Map.fetch(params, key) do
      {:ok, value} -> value
      :error -> Map.get(params, Atom.to_string(key), default)
    end
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil
end
