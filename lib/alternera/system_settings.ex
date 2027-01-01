defmodule Alternera.SystemSettings do
  @moduledoc """
  Persistence facade for installation-wide settings that are NOT the licence
  key — outbound email (SMTP), the assistant's switch and retention, and the
  SSRF allowlist saved on Admin → Allowed addresses (`put_ssrf_allowlist/1`; the dial
  path reads its snapshot, `Alternera.SsrfAllowlist`), and the Database offline
  mode (`put_database_offline_mode/1`; read as `Alternera.DatabaseOfflineMode`'s
  snapshot). Mirrors
  `Alternera.Licensing.Store`: wraps the singleton
  `Alternera.Accounts.InstallationSettings` row so callers never touch
  that resource, its actor, or its policy bypass directly. Every read and
  write goes through as `Alternera.SystemActor`, `authorize?: false` —
  the web layer (the Admin page) is responsible for authorizing the
  operator action before calling here.

  There is no environment-variable fallback for email configuration: a fresh
  install with no saved row has email DISABLED, and the whole feature sits
  behind the `:multi_user` licensing gate (`put_email/1` refuses to write,
  and `email_enabled?/0` reports disabled, on an unlicensed installation —
  see `Alternera.Licensing`).

  No caching: `email/0` is one indexed row read per call. Email sends and
  Admin page mounts are rare enough that this is fine, and it means a
  changed setting takes effect on the very next call — unlike
  `Alternera.Licensing`, which snapshots into `persistent_term` because
  `feature_enabled?/1` is on hot paths (every TLS accept, etc).

  ## The assistant settings

  `assistant/0`, `assistant_enabled?/0` and `put_assistant/1` are NOT gated
  on `:multi_user` (the assistant has its own `:assistant` gate, checked by
  `Alternera.Assistant.Availability`). Unlike `email/0` they are cached
  in `:persistent_term`, because the layout asks `assistant_enabled?/0` on
  every mount: `put_assistant/1` refreshes the cache, a missing term is
  read through from the database, and an entry older than 30 seconds is
  read again so a write on another node of a cluster shows up.
  `clear_assistant_cache/0` drops it.

  ## Test override

  Same mechanism as `Alternera.Licensing.put_test_override/2`: a
  process-dictionary override, scoped to the calling process and every
  process that lists it in `$callers` (so LiveView and `Task` children
  inherit it), instead of a real DB write — a singleton row upserted from
  many async sandboxed tests would serialize them on a row lock. Compiled
  only when `config :alternera, :licensing_test_overrides` is true
  (`config/test.exs`); everywhere else the setters raise and there is no way
  to reach the override branch.

      SystemSettings.put_test_override(:email, %{enabled: true, sender_address: "a@b.com"})
      SystemSettings.delete_test_override(:email)

  An override REPLACES the whole map returned by `email/0` (merged over the
  disabled defaults for any key the caller left out) — it does not read or
  write the database row at all, so it never round-trips through
  `put_email/1`.

  ### Test-env default: email defaults to ENABLED, not disabled

  The wider test suite exercises confirmation, password-reset and
  change-email mail (`Swoosh.Adapters.Test`) without ever configuring email
  explicitly. If `email/0` fell back to the true "no row ⇒ disabled"
  default in that environment, every one of those tests would need its own
  `put_test_override/2` just to send mail at all. Instead, ONLY inside the
  `@test_overrides` compiled branch, and ONLY when no row exists in the
  database AND no test override is active, `email/0` returns
  `config :alternera, :system_settings_test_email_default` (set in
  `config/test.exs`) merged over the disabled defaults, instead of the
  disabled defaults themselves. A row that DOES exist (e.g. a test that
  called `put_email/1` itself) always wins over this fallback — the
  fallback only stands in for a row that was never written. Tests that need
  to see the true "no row" disabled shape should assert directly against
  `Ash.Resource.Info.attribute(InstallationSettings, :email_enabled).default`
  rather than through this facade in the test environment.
  """

  require Logger

  alias Alternera.Accounts.InstallationSettings
  alias Alternera.DatabaseOfflineMode
  alias Alternera.SsrfAllowlist
  alias Alternera.SystemActor
  alias Alternera.Vault

  @test_overrides Application.compile_env(:alternera, :licensing_test_overrides, false)

  @type auth :: :password | :oauth2_client_credentials

  @type email_settings :: %{
          enabled: boolean(),
          relay: String.t() | nil,
          port: pos_integer(),
          username: String.t() | nil,
          password: String.t() | nil,
          password_set?: boolean(),
          tls: :always | :if_available | :never,
          ssl: boolean(),
          sender_name: String.t(),
          sender_address: String.t() | nil,
          auth: auth(),
          oauth_token_url: String.t() | nil,
          oauth_client_id: String.t() | nil,
          oauth_scope: String.t() | nil,
          oauth_client_secret: String.t() | nil,
          oauth_client_secret_set?: boolean()
        }

  @disabled_defaults %{
    enabled: false,
    relay: nil,
    port: 587,
    username: nil,
    password: nil,
    password_set?: false,
    tls: :always,
    ssl: false,
    sender_name: "Alternera",
    sender_address: nil,
    auth: :password,
    oauth_token_url: nil,
    oauth_client_id: nil,
    oauth_scope: nil,
    oauth_client_secret: nil,
    oauth_client_secret_set?: false
  }

  @valid_auth_values [:password, :oauth2_client_credentials]

  @type assistant_settings :: %{
          enabled: boolean(),
          retention_days: pos_integer(),
          backends: %{String.t() => map()},
          default_backend: String.t(),
          record_tenant_id: String.t() | nil,
          anthropic_api_key_set?: boolean(),
          openai_api_key_set?: boolean()
        }

  @assistant_defaults %{
    enabled: true,
    retention_days: 30,
    backends: %{},
    default_backend: "claude_code",
    record_tenant_id: nil,
    anthropic_api_key_set?: false,
    openai_api_key_set?: false
  }

  # The API backends whose key the installation stores: backend id => its
  # column, its action arguments (new key, clear), and the entry of
  # `config :alternera, :assistant_api_keys` (set from
  # `ASSISTANT_PROVIDER_API_KEY` / `ASSISTANT_CHAT_API_KEY`, or the older
  # `ASSISTANT_ANTHROPIC_API_KEY` / `ASSISTANT_OPENAI_API_KEY`) that
  # replaces it.
  @api_keys %{
    "anthropic_api" =>
      {:assistant_anthropic_api_key_encrypted, :anthropic_api_key, :clear_anthropic_api_key,
       :anthropic},
    "openai_api" =>
      {:assistant_openai_api_key_encrypted, :openai_api_key, :clear_openai_api_key, :openai}
  }
  @assistant_cache_key {__MODULE__, :assistant}
  @assistant_cache_ttl_ms 30_000

  @doc """
  The installation's email configuration. No stored row (a fresh install,
  or one where email has never been configured) means disabled — see the
  moduledoc for the test-environment exception. A database read error is
  logged and treated the same as "no row" (fail closed: never let a
  transient DB error be mistaken for "email is configured"). A password
  that fails to Vault-decrypt is logged and reported as unset rather than
  failing the whole read — every other field on the row is still good.
  """
  @spec email() :: email_settings()
  def email, do: settings_source()

  @doc """
  Whether the installation should attempt to send email at all: the stored
  `enabled` flag AND the `:multi_user` licensing gate. Free-mode
  installations never send email even with `enabled: true` left over from a
  lapsed licence.
  """
  @spec email_enabled?() :: boolean()
  def email_enabled?, do: email_enabled?(email())

  @doc """
  The same question asked of settings already in hand. `email/0` does not
  cache — it is one indexed row read plus a Vault decrypt of both secrets
  every time — so one logical send reads once and asks this, rather than
  calling `email_enabled?/0` and `email/0` back to back.
  """
  @spec email_enabled?(email_settings()) :: boolean()
  def email_enabled?(settings) when is_map(settings) do
    settings.enabled and Alternera.Licensing.feature_enabled?(:multi_user)
  end

  @doc """
  Update the installation's email configuration. Refuses with
  `{:error, :not_licensed}` (logged) when the `:multi_user` licensing
  feature is not enabled — checked before anything is written, so a lapsed
  licence can never be used to change stored email settings via this
  facade.

  `params` accepts:

    * `:enabled` — boolean
    * `:relay` — SMTP relay hostname
    * `:port` — SMTP relay port
    * `:username` — SMTP auth username (also the mailbox address XOAUTH2
      authenticates as, when `:auth` is `:oauth2_client_credentials`)
    * `:password` — new SMTP password; blank/omitted KEEPS the currently
      stored password
    * `:clear_password` — when true, removes the stored password regardless
      of `:password`
    * `:tls` — `:always` | `:if_available` | `:never`
    * `:ssl` — boolean
    * `:sender_name` — display name mail is sent from
    * `:sender_address` — From address mail is sent from
    * `:auth` — `:password` | `:oauth2_client_credentials`, or the same as a
      string (from an HTML form); refused with `{:error, :invalid_auth}`
      (logged) for anything else — this never calls `String.to_atom/1` on
      caller input
    * `:oauth_token_url` — OAuth2 client-credentials token endpoint
    * `:oauth_client_id` — OAuth2 client id
    * `:oauth_scope` — OAuth2 scope
    * `:oauth_client_secret` — new OAuth2 client secret; blank/omitted KEEPS
      the currently stored secret
    * `:clear_oauth_client_secret` — when true, removes the stored OAuth2
      client secret regardless of `:oauth_client_secret`

  Returns `{:ok, email_settings()}` on success (the settings as they now
  read, i.e. `email/0`'s shape) or `{:error, term()}`.
  """
  @spec put_email(map()) :: {:ok, email_settings()} | {:error, term()}
  def put_email(params) when is_map(params) do
    if Alternera.Licensing.feature_enabled?(:multi_user) do
      do_put_email(params)
    else
      Logger.warning(
        "[SystemSettings] refused to update email settings: installation is not licensed for :multi_user"
      )

      {:error, :not_licensed}
    end
  end

  @doc """
  The assistant's installation settings: `%{enabled: boolean, retention_days:
  pos_integer, backends, default_backend, record_tenant_id,
  anthropic_api_key_set?, openai_api_key_set?}`: the config of each backend
  (string keys), the default backend, the tenant whose conversations' model
  calls are recorded (nil: none; `Alternera.AssistantTraffic`), and whether each API key is set, from the environment or
  stored. The keys themselves are never in it (`assistant_api_key/1`). No
  stored row means the defaults (`enabled: true`, `retention_days: 30`, no
  backend config, `default_backend: "claude_code"`). Served from the `:persistent_term` cache when it is
  fresh; a database read error is logged, answers the defaults for this call
  and is not cached.
  """
  @spec assistant() :: assistant_settings()
  def assistant, do: assistant_source()

  @doc """
  Whether the installation switch for the assistant is on (default: on).
  This is the switch only — `Alternera.Assistant.Availability.enabled?/0`
  adds the licence and the detection of a coding agent.
  """
  @spec assistant_enabled?() :: boolean()
  def assistant_enabled?, do: assistant().enabled

  @doc """
  The API key of `backend` (`"anthropic_api"` or `"openai_api"`): the
  environment's when set, else the stored one, decrypted. Nil when neither
  is set or the stored one does not decrypt (logged). Read on every call,
  never cached, and never logged.
  """
  @spec assistant_api_key(String.t()) :: String.t() | nil
  def assistant_api_key(backend) do
    case Map.fetch(@api_keys, backend) do
      {:ok, {column, _arg, _clear, env_name}} ->
        env_api_key(env_name) || stored_api_key(column, backend)

      :error ->
        nil
    end
  end

  @doc "Whether `backend`'s API key comes from the environment (a stored one is then unused)."
  @spec assistant_api_key_from_env?(String.t()) :: boolean()
  def assistant_api_key_from_env?(backend) do
    case Map.fetch(@api_keys, backend) do
      {:ok, {_column, _arg, _clear, env_name}} -> env_api_key(env_name) != nil
      :error -> false
    end
  end

  defp env_api_key(name) do
    case Keyword.get(Alternera.ScopedEnv.get(:assistant_api_keys, []), name) do
      key when is_binary(key) and key != "" -> key
      _ -> nil
    end
  end

  defp stored_api_key(column, backend) do
    case Ash.read(InstallationSettings, actor: actor(), authorize?: false) do
      {:ok, [%InstallationSettings{} = row | _]} ->
        {key, _set?} = decrypt_secret(Map.get(row, column), "#{backend} API key")
        key

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.error("[SystemSettings] failed to read the #{backend} API key: #{inspect(error)}")
        nil
    end
  end

  @doc """
  Update the assistant's installation settings. `params` takes `:enabled`
  (boolean), `:retention_days` (1..3650), `:backends` (backend id => its
  config, replacing the stored map), `:default_backend`, `:record_tenant_id`
  (a tenant id, or nil or blank to record no model calls), and per API backend
  a new key (`:anthropic_api_key`, `:openai_api_key`; blank keeps the stored
  one) or a clear (`:clear_anthropic_api_key`, `:clear_openai_api_key`), as
  atoms or strings; a key left out keeps its stored value. Not gated on
  `:multi_user`. Writes only the assistant columns, and a key's column only
  when this call sets or clears that key, so the licence key, the email
  configuration and an untouched key stay as they are. Refreshes the cache
  before returning.

  Returns `{:ok, assistant_settings()}` or `{:error, term()}` (logged).
  """
  @spec put_assistant(map()) :: {:ok, assistant_settings()} | {:error, term()}
  def put_assistant(params) when is_map(params) do
    current = assistant()

    action_params =
      %{
        assistant_enabled: fetch_present_value(params, [:enabled, "enabled"], current.enabled),
        assistant_retention_days:
          fetch_present_value(params, [:retention_days, "retention_days"], current.retention_days),
        assistant_backends:
          fetch_present_value(params, [:backends, "backends"], current.backends),
        assistant_default_backend:
          fetch_present_value(
            params,
            [:default_backend, "default_backend"],
            current.default_backend
          ),
        assistant_record_tenant_id:
          params
          |> fetch_present_value(
            [:record_tenant_id, "record_tenant_id"],
            current.record_tenant_id
          )
          |> blank_to_nil()
      }
      |> Map.merge(key_params(params))

    upsert_fields =
      [
        :assistant_enabled,
        :assistant_retention_days,
        :assistant_backends,
        :assistant_default_backend,
        :assistant_record_tenant_id
      ] ++ key_columns_touched(action_params)

    case InstallationSettings.set_assistant_settings(action_params,
           actor: actor(),
           authorize?: false,
           upsert_fields: upsert_fields
         ) do
      {:ok, row} ->
        settings = assistant_from_row(row)
        put_assistant_cache(settings)
        {:ok, settings}

      {:error, error} = result ->
        Logger.error("[SystemSettings] failed to update assistant settings: #{inspect(error)}")
        result
    end
  end

  @doc """
  The SSRF allowlist saved on Admin → Allowed addresses, as stored, whether or not the
  `:multi_user` gate counts it. Reads the database: the dial path reads the
  snapshot instead (`Alternera.SsrfAllowlist`), which
  `SsrfAllowlist.Loader` fills from here. `:error` (logged) when the row
  cannot be read; a missing row is an empty list.
  """
  @spec read_ssrf_allowlist() :: {:ok, [String.t()]} | :error
  def read_ssrf_allowlist do
    case Ash.read(InstallationSettings, actor: actor(), authorize?: false) do
      {:ok, [%InstallationSettings{ssrf_allowlist: hosts} | _]} ->
        {:ok, hosts || []}

      {:ok, []} ->
        {:ok, []}

      {:error, error} ->
        Logger.error("[SystemSettings] failed to read the SSRF allowlist: #{inspect(error)}")
        :error
    end
  end

  @doc """
  Saves the SSRF allowlist entered on Admin → Allowed addresses, replacing the saved
  one. `hosts` is a list or a string separated by commas, whitespace or
  newlines; it is normalised and checked by
  `Alternera.SsrfAllowlist.normalize/1`. Gated on `:multi_user`
  like `put_email/1`. On success this node's snapshot is replaced before
  the save is announced to the others, so the next dial here sees it.

  Returns `{:ok, hosts}`, `{:error, {:invalid, [{entry, message}]}}`,
  `{:error, :not_licensed}` or `{:error, term()}`; every error is logged.
  """
  @spec put_ssrf_allowlist([String.t()] | String.t()) ::
          {:ok, [String.t()]} | {:error, term()}
  def put_ssrf_allowlist(hosts) when is_list(hosts) or is_binary(hosts) do
    with {:licensed, true} <- {:licensed, Alternera.Licensing.feature_enabled?(:multi_user)},
         {:ok, normalized} <- SsrfAllowlist.normalize(hosts),
         {:ok, row} <-
           InstallationSettings.set_ssrf_allowlist(%{ssrf_allowlist: normalized},
             actor: actor(),
             authorize?: false
           ) do
      saved = row.ssrf_allowlist
      :ok = SsrfAllowlist.put_saved(saved)
      announce_ssrf_allowlist(saved)
      {:ok, saved}
    else
      {:licensed, false} ->
        Logger.warning(
          "[SystemSettings] refused to update the SSRF allowlist: installation is not " <>
            "licensed for :multi_user"
        )

        {:error, :not_licensed}

      {:error, [{_entry, _message} | _] = errors} ->
        Logger.warning("[SystemSettings] refused SSRF allowlist entries: #{inspect(errors)}")
        {:error, {:invalid, errors}}

      {:error, error} = result ->
        Logger.error("[SystemSettings] failed to save the SSRF allowlist: #{inspect(error)}")
        result
    end
  end

  # The save is in the database and this node's snapshot already; a failed
  # announcement only delays the other nodes until their periodic re-read.
  defp announce_ssrf_allowlist(saved) do
    case SsrfAllowlist.broadcast_change() do
      :ok ->
        Logger.info("[SystemSettings] SSRF allowlist saved: #{inspect(saved)}")

      {:error, reason} ->
        Logger.warning(
          "[SystemSettings] SSRF allowlist saved, but announcing it to the other nodes " <>
            "failed: #{inspect(reason)}"
        )
    end
  end

  @doc """
  The Database offline mode as stored. The running node reads its snapshot
  (`Alternera.DatabaseOfflineMode`), which its loader fills from here.
  `:error` (logged) when the row cannot be read; a missing row is the default.
  """
  @spec read_database_offline_mode() :: {:ok, DatabaseOfflineMode.settings()} | :error
  def read_database_offline_mode do
    case Ash.read(InstallationSettings, actor: actor(), authorize?: false) do
      {:ok, [row | _]} ->
        {:ok, offline_mode(row)}

      {:ok, []} ->
        {:ok, DatabaseOfflineMode.defaults()}

      {:error, error} ->
        Logger.error("[SystemSettings] failed to read the offline mode: #{inspect(error)}")
        :error
    end
  rescue
    error ->
      Logger.error("[SystemSettings] failed to read the offline mode: #{inspect(error)}")
      :error
  catch
    :exit, reason ->
      Logger.error("[SystemSettings] failed to read the offline mode: #{inspect(reason)}")
      :error
  end

  @doc """
  Saves the Database offline mode and applies it here, then announces it to
  the other nodes. `{:error, :public_key}` when it is switched on while the
  installation's key is the public one. Every error is logged.
  """
  @spec put_database_offline_mode(%{enabled: boolean(), spool_max_bytes: pos_integer()}) ::
          {:ok, DatabaseOfflineMode.settings()} | {:error, term()}
  def put_database_offline_mode(%{enabled: enabled, spool_max_bytes: max_bytes}) do
    attrs = %{database_offline_mode_enabled: enabled, recording_spool_max_bytes: max_bytes}

    with false <- enabled and DatabaseOfflineMode.public_key?(),
         {:ok, row} <-
           InstallationSettings.set_database_offline_mode(attrs,
             actor: actor(),
             authorize?: false
           ) do
      settings = offline_mode(row)
      :ok = DatabaseOfflineMode.put(settings)
      announce_offline_mode(settings)
      {:ok, settings}
    else
      true ->
        Logger.warning(
          "[SystemSettings] refused to turn on the offline mode: CLOAK_KEY is missing or public"
        )

        {:error, :public_key}

      {:error, error} = result ->
        Logger.error("[SystemSettings] failed to save the offline mode: #{inspect(error)}")
        result
    end
  end

  defp offline_mode(row) do
    %{
      enabled: row.database_offline_mode_enabled,
      spool_max_bytes: row.recording_spool_max_bytes
    }
  end

  # Saved and applied here already; the other nodes re-read it every minute.
  defp announce_offline_mode(settings) do
    case DatabaseOfflineMode.broadcast_change() do
      :ok ->
        Logger.info("[SystemSettings] offline mode saved: #{inspect(settings)}")

      {:error, reason} ->
        Logger.warning(
          "[SystemSettings] offline mode saved, but announcing it to the other nodes " <>
            "failed: #{inspect(reason)}"
        )
    end
  end

  @doc "Drops the cached assistant settings; the next read goes to the database."
  @spec clear_assistant_cache() :: :ok
  def clear_assistant_cache do
    :persistent_term.erase(@assistant_cache_key)
    :ok
  end

  defp cached_assistant do
    case :persistent_term.get(@assistant_cache_key, nil) do
      {settings, stamp} ->
        if System.monotonic_time(:millisecond) - :atomics.get(stamp, 1) < @assistant_cache_ttl_ms do
          settings
        else
          reread_assistant(settings)
        end

      nil ->
        reread_assistant(@assistant_defaults)
    end
  end

  defp reread_assistant(fallback) do
    case fetch_assistant() do
      {:ok, settings} ->
        put_assistant_cache(settings)
        settings

      :error ->
        fallback
    end
  end

  # Replacing a persistent term makes the VM scan every process, so the term
  # is only rewritten when the settings changed; a re-read that finds the
  # same values just moves the timestamp, which lives in an `:atomics` the
  # term points at.
  defp put_assistant_cache(settings) do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@assistant_cache_key, nil) do
      {^settings, stamp} ->
        :atomics.put(stamp, 1, now)

      {_previous, stamp} ->
        :atomics.put(stamp, 1, now)
        :persistent_term.put(@assistant_cache_key, {settings, stamp})

      nil ->
        stamp = :atomics.new(1, signed: true)
        :atomics.put(stamp, 1, now)
        :persistent_term.put(@assistant_cache_key, {settings, stamp})
    end
  end

  defp fetch_assistant do
    case Ash.read(InstallationSettings, actor: actor(), authorize?: false) do
      {:ok, [%InstallationSettings{} = row | _]} ->
        {:ok, assistant_from_row(row)}

      {:ok, []} ->
        {:ok, @assistant_defaults}

      {:error, error} ->
        Logger.error("[SystemSettings] failed to fetch assistant settings: #{inspect(error)}")
        :error
    end
  end

  # A new key (blank keeps the stored one) or a clear, per API backend.
  defp key_params(params) do
    Enum.reduce(@api_keys, %{}, fn {_backend, {_column, arg, clear, _env}}, acc ->
      acc
      |> Map.put(arg, fetch(params, [arg, Atom.to_string(arg)]))
      |> Map.put(clear, fetch(params, [clear, Atom.to_string(clear)]) in [true, "true"])
    end)
  end

  defp key_columns_touched(action_params) do
    for {_backend, {column, arg, clear, _env}} <- @api_keys,
        Map.get(action_params, clear) == true or present_secret?(Map.get(action_params, arg)),
        do: column
  end

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(value), do: value

  defp present_secret?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_secret?(_value), do: false

  defp assistant_from_row(row) do
    %{
      enabled: row.assistant_enabled,
      retention_days: row.assistant_retention_days,
      backends: row.assistant_backends || %{},
      default_backend: row.assistant_default_backend || "claude_code",
      record_tenant_id: row.assistant_record_tenant_id,
      anthropic_api_key_set?:
        not is_nil(row.assistant_anthropic_api_key_encrypted) or
          assistant_api_key_from_env?("anthropic_api"),
      openai_api_key_set?:
        not is_nil(row.assistant_openai_api_key_encrypted) or
          assistant_api_key_from_env?("openai_api")
    }
  end

  defp fetch_present_value(map, keys, default) do
    case fetch_present(map, keys) do
      {:ok, value} -> value
      :not_present -> default
    end
  end

  # {external param keys (atom and string form), accepted attribute}. Only
  # keys the CALLER actually supplied are put into the action params below —
  # this is a create-backed upsert, so an attribute simply absent from the
  # changeset falls back to its declared default (fine: `email_enabled` etc.
  # all have sane defaults), but an attribute explicitly set to `nil` is
  # validated against `allow_nil?` right away. Building the map by presence
  # rather than `Map.get/3` (which can't tell "omitted" from "sent as nil")
  # is what makes a partial call — e.g. only `%{sender_address: "..."}` —
  # resolve the OTHER fields to their attribute defaults instead of an
  # explicit-nil error on `email_enabled`/`smtp_port` (both `allow_nil?
  # false`). See `system_settings_test.exs`'s format-validation tests.
  #
  # `:auth` is deliberately NOT in this list — casting a caller-supplied
  # string to the `smtp_auth` atom safely (never `String.to_atom/1`) needs
  # its own step; see `put_auth/2`.
  @field_map [
    {[:enabled, "enabled"], :email_enabled},
    {[:relay, "relay"], :smtp_relay},
    {[:port, "port"], :smtp_port},
    {[:username, "username"], :smtp_username},
    {[:tls, "tls"], :smtp_tls},
    {[:ssl, "ssl"], :smtp_ssl},
    {[:sender_name, "sender_name"], :email_sender_name},
    {[:sender_address, "sender_address"], :email_sender_address},
    {[:oauth_token_url, "oauth_token_url"], :oauth_token_url},
    {[:oauth_client_id, "oauth_client_id"], :oauth_client_id},
    {[:oauth_scope, "oauth_scope"], :oauth_scope}
  ]

  defp do_put_email(params) do
    case build_action_params(params) do
      {:ok, action_params} ->
        write(action_params)

      {:error, reason} = error ->
        Logger.error("[SystemSettings] refused to update email settings: #{inspect(reason)}")
        error
    end
  end

  defp build_action_params(params) do
    base =
      @field_map
      |> Enum.reduce(%{}, fn {keys, attr}, acc ->
        case fetch_present(params, keys) do
          {:ok, value} -> Map.put(acc, attr, value)
          :not_present -> acc
        end
      end)

    with {:ok, base} <- put_auth(base, params) do
      {:ok,
       base
       |> Map.put(:smtp_password, fetch(params, [:password, "password"]))
       |> Map.put(
         :clear_smtp_password,
         fetch(params, [:clear_password, "clear_password"]) || false
       )
       |> Map.put(
         :oauth_client_secret,
         fetch(params, [:oauth_client_secret, "oauth_client_secret"])
       )
       |> Map.put(
         :clear_oauth_client_secret,
         fetch(params, [:clear_oauth_client_secret, "clear_oauth_client_secret"]) || false
       )}
    end
  end

  defp put_auth(base, params) do
    case fetch_present(params, [:auth, "auth"]) do
      :not_present ->
        {:ok, base}

      {:ok, value} ->
        case cast_auth(value) do
          {:ok, atom} -> {:ok, Map.put(base, :smtp_auth, atom)}
          :error -> {:error, :invalid_auth}
        end
    end
  end

  defp cast_auth(value) when value in @valid_auth_values, do: {:ok, value}
  defp cast_auth("password"), do: {:ok, :password}
  defp cast_auth("oauth2_client_credentials"), do: {:ok, :oauth2_client_credentials}
  defp cast_auth(_other), do: :error

  defp write(action_params) do
    # `InstallationSettings.email_columns/0` is the one list of email columns
    # an upsert may write (never `license_key`, never a secret column); the
    # secret columns are added only for the ones this call actually touches.
    upsert_fields = InstallationSettings.email_columns() ++ secret_upsert_fields(action_params)

    case InstallationSettings.set_email_settings(action_params,
           actor: actor(),
           authorize?: false,
           upsert_fields: upsert_fields
         ) do
      {:ok, _settings} ->
        {:ok, email()}

      {:error, error} = result ->
        Logger.error("[SystemSettings] failed to update email settings: #{inspect(error)}")
        result
    end
  end

  defp secret_upsert_fields(action_params) do
    Enum.concat(
      if(touching_password?(action_params), do: [:smtp_password_encrypted], else: []),
      if(touching_oauth_secret?(action_params), do: [:oauth_client_secret_encrypted], else: [])
    )
  end

  defp touching_password?(%{clear_smtp_password: true}), do: true

  defp touching_password?(%{smtp_password: password}) when is_binary(password),
    do: String.trim(password) != ""

  defp touching_password?(_), do: false

  defp touching_oauth_secret?(%{clear_oauth_client_secret: true}), do: true

  defp touching_oauth_secret?(%{oauth_client_secret: secret}) when is_binary(secret),
    do: String.trim(secret) != ""

  defp touching_oauth_secret?(_), do: false

  defp fetch_present(map, keys) do
    Enum.find_value(keys, :not_present, fn key ->
      if Map.has_key?(map, key), do: {:ok, Map.get(map, key)}
    end)
  end

  defp fetch(map, keys) do
    Enum.find_value(keys, fn key -> Map.get(map, key) end)
  end

  defp actor, do: SystemActor.new()

  defp fetch_from_store do
    case Ash.read(InstallationSettings, actor: actor(), authorize?: false) do
      {:ok, [%InstallationSettings{} = row | _]} ->
        from_row(row)

      {:ok, []} ->
        :no_row

      {:error, error} ->
        Logger.error("[SystemSettings] failed to fetch email settings: #{inspect(error)}")
        :no_row
    end
  end

  defp from_row(row) do
    {password, password_set?} = decrypt_secret(row.smtp_password_encrypted, "SMTP password")

    {oauth_client_secret, oauth_client_secret_set?} =
      decrypt_secret(row.oauth_client_secret_encrypted, "OAuth2 client secret")

    %{
      enabled: row.email_enabled,
      relay: row.smtp_relay,
      port: row.smtp_port,
      username: row.smtp_username,
      password: password,
      password_set?: password_set?,
      tls: row.smtp_tls,
      ssl: row.smtp_ssl,
      sender_name: row.email_sender_name,
      sender_address: row.email_sender_address,
      auth: row.smtp_auth,
      oauth_token_url: row.oauth_token_url,
      oauth_client_id: row.oauth_client_id,
      oauth_scope: row.oauth_scope,
      oauth_client_secret: oauth_client_secret,
      oauth_client_secret_set?: oauth_client_secret_set?
    }
  end

  # `label` is only used in the log line, never in the returned value — the
  # decrypted secret itself is never logged either way, here or by the
  # caller (`nil` on failure, same as "no secret stored").
  defp decrypt_secret(nil, _label), do: {nil, false}

  defp decrypt_secret(ciphertext, label) do
    case Vault.safe_decrypt(ciphertext) do
      {:ok, plaintext} ->
        {plaintext, true}

      {:error, reason} ->
        Logger.error("[SystemSettings] failed to decrypt stored #{label}: #{inspect(reason)}")

        # Unset, not "stored": the Email page shows its "sending will fail"
        # warning off this flag, and a secret nobody can decrypt sends nothing.
        {nil, false}
    end
  end

  if @test_overrides do
    @email_pdict_key :alternera_system_settings_email_override
    @assistant_pdict_key :alternera_system_settings_assistant_override

    @doc """
    Test-only. Scopes an email-settings override to the calling process and
    every process that lists it in `$callers`. See the moduledoc. Only
    compiled when `config :alternera, :licensing_test_overrides, true`
    (`config/test.exs`).
    """
    @spec put_test_override(:email | :assistant, map()) :: :ok
    def put_test_override(:email, settings) when is_map(settings) do
      Process.put(@email_pdict_key, settings)
      :ok
    end

    # `:assistant` replaces `assistant/0` (merged over its defaults) for the
    # calling process tree, so a test can switch the assistant off without
    # touching the shared `:persistent_term` cache.
    def put_test_override(:assistant, settings) when is_map(settings) do
      Process.put(@assistant_pdict_key, settings)
      :ok
    end

    @doc "Test-only. Drops an override placed by `put_test_override/2`."
    @spec delete_test_override(:email | :assistant) :: :ok
    def delete_test_override(:email) do
      Process.delete(@email_pdict_key)
      :ok
    end

    def delete_test_override(:assistant) do
      Process.delete(@assistant_pdict_key)
      :ok
    end

    defp assistant_source do
      override =
        case Process.get(@assistant_pdict_key, :__no_override__) do
          :__no_override__ -> caller_override(@assistant_pdict_key, Process.get(:"$callers", []))
          value -> {:ok, value}
        end

      case override do
        {:ok, value} -> Map.merge(@assistant_defaults, value)
        nil -> cached_assistant()
      end
    end

    defp settings_source do
      case test_override() do
        {:ok, value} -> Map.merge(@disabled_defaults, value)
        nil -> Map.merge(@disabled_defaults, test_default_fallback())
      end
    end

    defp test_default_fallback do
      case fetch_from_store() do
        :no_row -> Application.get_env(:alternera, :system_settings_test_email_default, %{})
        settings -> settings
      end
    end

    defp test_override do
      case Process.get(@email_pdict_key, :__no_override__) do
        :__no_override__ -> caller_override(@email_pdict_key, Process.get(:"$callers", []))
        value -> {:ok, value}
      end
    end

    defp caller_override(_key, []), do: nil

    defp caller_override(key, [pid | rest]) do
      # The one key, not the whole dictionary (`ScopedEnv.caller_override/2`).
      case Process.info(pid, {:dictionary, key}) do
        {_, value} when value != :undefined -> {:ok, value}
        _ -> caller_override(key, rest)
      end
    end
  else
    @spec put_test_override(:email | :assistant, map()) :: no_return()
    def put_test_override(_kind, _value) do
      raise "SystemSettings test overrides are only available when :licensing_test_overrides is set"
    end

    @spec delete_test_override(:email | :assistant) :: no_return()
    def delete_test_override(_kind) do
      raise "SystemSettings test overrides are only available when :licensing_test_overrides is set"
    end

    defp settings_source do
      case fetch_from_store() do
        :no_row -> @disabled_defaults
        settings -> settings
      end
    end

    defp assistant_source, do: cached_assistant()
  end
end
