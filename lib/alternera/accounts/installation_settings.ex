defmodule Alternera.Accounts.InstallationSettings do
  @moduledoc """
  Singleton row holding per-installation settings — the licence key, the
  installation's outbound email (SMTP) configuration, and the assistant's
  installation switch, retention and backends.

  There is exactly one row, `id: "installation"`. It exists so a single
  Alternera install (which may run several tenants) has one place to
  store settings entered through the UI, rather than something tenant-scoped
  or environment-configured. The `license_key` column holds the opaque,
  signed licence key string as issued (format `"RPL1-…"`); verifying and
  decoding it is `Alternera.Licensing.License`'s job, not this
  resource's — this table only persists the raw value. The `email_*` and
  `smtp_*` columns hold the Admin → Email page's mail configuration; there
  is no environment-variable fallback for any of them — a fresh install with
  no saved row has email DISABLED (`email_enabled` defaults to `false`).

  The assistant columns: `assistant_backends` (non-secret per-backend
  config keyed by backend id), `assistant_default_backend`, and the
  Vault-encrypted `assistant_anthropic_api_key_encrypted` /
  `assistant_openai_api_key_encrypted`, set through the same
  `SetEncryptedSecret` pattern as the SMTP password.

  The `trusted_roots_*` columns are the upstream trust store's own
  settings (`Alternera.SSL.TrustStore`): what happens to a root of the
  host's store that Mozilla removed, the copy of Mozilla's list of removed
  roots last applied, and the scheduled check.

  `ssrf_allowlist` holds the hosts the operator allowed through the SSRF
  guard from Admin → Allowed addresses, on top of the `SSRF_CONNECT_ALLOWLIST` /
  `:ssrf_connect_allowlist` list. It only counts while the `:multi_user`
  licensing gate is on, and it is read and written only through
  `Alternera.SystemSettings`, which normalises the entries
  (`Alternera.SsrfAllowlist.normalize/1`) before
  `:set_ssrf_allowlist` validates and stores them.

  `smtp_password_encrypted` and `oauth_client_secret_encrypted` are
  Vault(Cloak AES-GCM)-encrypted, the same pattern as
  `SSL.ServerCertificate.key_pem_encrypted` — neither plaintext secret is
  ever persisted or echoed back; see
  `Alternera.Accounts.Changes.SetEncryptedSecret`. `smtp_auth` picks
  between the two SMTP authentication methods this table can configure:
  `:password` (SMTP AUTH with `smtp_username`/`smtp_password_encrypted`) or
  `:oauth2_client_credentials` (`Alternera.Email.OAuthToken` fetches an
  access token from `oauth_token_url` with `oauth_client_id` /
  `oauth_client_secret_encrypted` / `oauth_scope`, then `Alternera.Email`
  sends it as the SMTP password via AUTH XOAUTH2 — `smtp_username` still
  names the mailbox).

  This is a GLOBAL infrastructure table, like
  `Alternera.Monitoring.InstanceRegistry` — it is not scoped to a
  tenant and has no `multitenancy` block. Callers should go through
  `Alternera.Licensing.Store` (licence key) or `Alternera.SystemSettings`
  (email, assistant, SSRF allowlist) rather than calling this resource
  directly.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.SsrfAllowlist

  postgres do
    table "installation_settings"
    repo Alternera.Repo
  end

  code_interface do
    domain Alternera.Accounts
    define :set_license_key, args: [:license_key]
    define :clear_license_key
    define :set_email_settings
    define :set_assistant_settings
    define :set_ssrf_allowlist
    define :set_database_offline_mode
    define :set_trusted_roots_dropped_policy
    define :set_trusted_roots_removed_list
    define :set_trusted_roots_check_interval
    define :set_trusted_roots_checked
  end

  # `:email_sender_address` and `:smtp_relay` are handed straight to an SMTP
  # client and (for the sender address) to Swoosh's `to`/`from` — the same
  # header/recipient-injection concern as `User.contains_control_char_or_whitespace?/1`
  # on `:change_email`. No valid relay hostname or unquoted address contains a
  # control character or whitespace, so refusing both here stays well short of
  # full format validation while closing that vector.
  defp contains_control_char_or_whitespace?(string) do
    String.match?(string, ~r/[\x00-\x1F\x7F]/) or String.match?(string, ~r/\s/u)
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""

  # `URI.new/1` alone is not enough: it happily parses a string containing
  # whitespace into a URI whose `path` just carries the space along, so the
  # https+host check below is paired with the same control-char/whitespace
  # refusal as the relay and sender address — the token URL is handed
  # straight to `Req.post/2` (`Alternera.Email.OAuthToken`).
  defp valid_https_url?(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host}} when is_binary(host) and host != "" -> true
      _ -> false
    end
  end

  # The email columns `:set_email_settings` writes: its `accept` list, its
  # static `upsert_fields` and — through `email_columns/0` —
  # `Alternera.SystemSettings`'s own `upsert_fields:` override, which
  # used to keep a third hand-maintained copy of exactly this list. Neither
  # secret column and never `license_key`: what may be wiped by an upsert is
  # decided here, in one place, so a new field cannot land in two of the
  # three lists.
  @email_columns [
    :email_enabled,
    :smtp_relay,
    :smtp_port,
    :smtp_username,
    :smtp_tls,
    :smtp_ssl,
    :email_sender_name,
    :email_sender_address,
    :smtp_auth,
    :oauth_token_url,
    :oauth_client_id,
    :oauth_scope
  ]

  @doc """
  The email columns `:set_email_settings` accepts and may upsert — the one
  source for that list. `Alternera.SystemSettings` builds its
  `upsert_fields:` override from this plus whichever secret columns the call
  actually means to touch.
  """
  @spec email_columns() :: [atom()]
  def email_columns, do: @email_columns

  actions do
    defaults [:read]

    create :set_license_key do
      primary? true
      upsert? true
      upsert_identity :primary_key
      upsert_fields [:license_key]

      accept [:license_key]

      change set_attribute(:id, "installation")
    end

    create :clear_license_key do
      upsert? true
      upsert_identity :primary_key
      upsert_fields [:license_key]

      change set_attribute(:id, "installation")
      change set_attribute(:license_key, nil)
    end

    create :set_assistant_settings do
      description """
      Upsert the assistant's installation switch, retention and backends.
      Called only from `Alternera.SystemSettings.put_assistant/1`. The
      static `upsert_fields` list only the non-secret assistant columns, so
      an upsert that passes no `upsert_fields:` override never clobbers the
      licence key, the email columns or a stored API key; the facade passes
      an override that adds the key columns it means to touch (see
      `Alternera.Accounts.Changes.SetEncryptedSecret`).
      """

      upsert? true
      upsert_identity :primary_key

      upsert_fields [
        :assistant_enabled,
        :assistant_retention_days,
        :assistant_backends,
        :assistant_default_backend,
        :assistant_record_tenant_id
      ]

      accept [
        :assistant_enabled,
        :assistant_retention_days,
        :assistant_backends,
        :assistant_default_backend,
        :assistant_record_tenant_id
      ]

      argument :anthropic_api_key, :string do
        allow_nil? true
        sensitive? true

        description """
        New Anthropic API key. Blank or omitted KEEPS the stored key — see
        `clear_anthropic_api_key` to remove it instead.
        """
      end

      argument :clear_anthropic_api_key, :boolean do
        allow_nil? false
        default false

        description "When true, removes the stored Anthropic API key regardless of `anthropic_api_key`."
      end

      argument :openai_api_key, :string do
        allow_nil? true
        sensitive? true

        description """
        New OpenAI API key. Blank or omitted KEEPS the stored key — see
        `clear_openai_api_key` to remove it instead.
        """
      end

      argument :clear_openai_api_key, :boolean do
        allow_nil? false
        default false

        description "When true, removes the stored OpenAI-compatible API key regardless of `openai_api_key`."
      end

      change set_attribute(:id, "installation")

      validate one_of(:assistant_default_backend, ["claude_code", "anthropic_api", "openai_api"])

      change {Alternera.Accounts.Changes.SetEncryptedSecret,
              value_argument: :anthropic_api_key,
              clear_argument: :clear_anthropic_api_key,
              target_attribute: :assistant_anthropic_api_key_encrypted}

      change {Alternera.Accounts.Changes.SetEncryptedSecret,
              value_argument: :openai_api_key,
              clear_argument: :clear_openai_api_key,
              target_attribute: :assistant_openai_api_key_encrypted}
    end

    create :set_ssrf_allowlist do
      description """
      Upsert the operator's SSRF allowlist. Called only from
      `Alternera.SystemSettings.put_ssrf_allowlist/1`, which validates
      and normalises the entries first
      (`Alternera.SsrfAllowlist.normalize/1`); the validation
      below re-checks each normalised entry. The `upsert_fields` list only
      `ssrf_allowlist`, so an upsert never clobbers the licence key, the
      email columns or the assistant columns.
      """

      upsert? true
      upsert_identity :primary_key
      upsert_fields [:ssrf_allowlist]

      accept [:ssrf_allowlist]

      change set_attribute(:id, "installation")

      validate fn changeset, _context ->
        changeset
        |> Ash.Changeset.get_attribute(:ssrf_allowlist)
        |> List.wrap()
        |> Enum.reduce_while(:ok, fn entry, :ok ->
          case SsrfAllowlist.validate_entry(entry) do
            :ok ->
              {:cont, :ok}

            {:error, message} ->
              {:halt, {:error, field: :ssrf_allowlist, message: "#{inspect(entry)}: #{message}"}}
          end
        end)
      end
    end

    create :set_database_offline_mode do
      description """
      Upsert the database offline mode: the switch and the room its recording
      spool may take. Called only from
      `Alternera.SystemSettings.put_database_offline_mode/1`; the upsert
      touches those columns alone.
      """

      upsert? true
      upsert_identity :primary_key
      upsert_fields [:database_offline_mode_enabled, :recording_spool_max_bytes]
      accept [:database_offline_mode_enabled, :recording_spool_max_bytes]
      change set_attribute(:id, "installation")
    end

    create :set_trusted_roots_dropped_policy do
      description """
      Upsert what happens to a root of the host's store that Mozilla removed.
      Called only from `Alternera.SSL.TrustStore`; the upsert touches
      that column alone.
      """

      upsert? true
      upsert_identity :primary_key
      upsert_fields [:trusted_roots_dropped_policy]
      accept [:trusted_roots_dropped_policy]
      change set_attribute(:id, "installation")
    end

    create :set_trusted_roots_removed_list do
      description """
      Upsert which copy of Mozilla's list of removed roots was last applied.
      Called only from `Alternera.SSL.TrustStore`; the upsert touches
      those columns alone.
      """

      upsert? true
      upsert_identity :primary_key
      upsert_fields [:trusted_roots_removed_list_sha256, :trusted_roots_removed_list_applied_at]
      accept [:trusted_roots_removed_list_sha256, :trusted_roots_removed_list_applied_at]

      change set_attribute(:id, "installation")
    end

    create :set_trusted_roots_check_interval do
      description """
      Upsert how often the scheduled check applies Mozilla's list of
      removed roots when it changed (`Alternera.Workers.TrustedRootsUpdateChecker`).
      Called only from `Alternera.SSL.TrustStore`.
      """

      upsert? true
      upsert_identity :primary_key
      upsert_fields [:trusted_roots_check_interval]
      accept [:trusted_roots_check_interval]
      change set_attribute(:id, "installation")
    end

    create :set_trusted_roots_checked do
      description """
      Upsert when the scheduled check last ran and what it found. Called only
      from `Alternera.Workers.TrustedRootsUpdateChecker`.
      """

      upsert? true
      upsert_identity :primary_key
      upsert_fields [:trusted_roots_last_checked_at, :trusted_roots_last_check_result]
      accept [:trusted_roots_last_checked_at, :trusted_roots_last_check_result]
      change set_attribute(:id, "installation")
    end

    create :set_email_settings do
      description """
      Upsert the installation's email configuration. Called only from
      `Alternera.SystemSettings.put_email/1`, never directly — that
      facade is what computes the `upsert_fields:` option this action needs
      to avoid clobbering the licence key (never in this action's `accept`)
      or either stored secret the caller did not mean to touch (see
      `Alternera.Accounts.Changes.SetEncryptedSecret`). The static
      `upsert_fields` below is a safe default for any OTHER caller: it never
      includes `smtp_password_encrypted` or `oauth_client_secret_encrypted`,
      so a call that does not pass an explicit `upsert_fields:` override can
      never wipe a stored secret.
      """

      upsert? true
      upsert_identity :primary_key

      accept @email_columns

      argument :smtp_password, :string do
        allow_nil? true
        sensitive? true

        description """
        New SMTP password. Blank or omitted KEEPS the currently stored
        password — see `clear_smtp_password` to remove it instead.
        """
      end

      argument :clear_smtp_password, :boolean do
        allow_nil? false
        default false
        description "When true, removes the stored SMTP password regardless of `smtp_password`."
      end

      argument :oauth_client_secret, :string do
        allow_nil? true
        sensitive? true

        description """
        New OAuth2 client secret. Blank or omitted KEEPS the currently
        stored secret — see `clear_oauth_client_secret` to remove it
        instead.
        """
      end

      argument :clear_oauth_client_secret, :boolean do
        allow_nil? false
        default false

        description """
        When true, removes the stored OAuth2 client secret regardless of
        `oauth_client_secret`.
        """
      end

      upsert_fields @email_columns

      change set_attribute(:id, "installation")

      change {Alternera.Accounts.Changes.SetEncryptedSecret,
              value_argument: :smtp_password,
              clear_argument: :clear_smtp_password,
              target_attribute: :smtp_password_encrypted}

      change {Alternera.Accounts.Changes.SetEncryptedSecret,
              value_argument: :oauth_client_secret,
              clear_argument: :clear_oauth_client_secret,
              target_attribute: :oauth_client_secret_encrypted}

      validate fn changeset, _context ->
        if Ash.Changeset.get_attribute(changeset, :email_enabled) do
          relay = Ash.Changeset.get_attribute(changeset, :smtp_relay)
          sender_address = Ash.Changeset.get_attribute(changeset, :email_sender_address)

          cond do
            blank?(relay) ->
              {:error, field: :smtp_relay, message: "is required when email is enabled"}

            blank?(sender_address) ->
              {:error, field: :email_sender_address, message: "is required when email is enabled"}

            true ->
              :ok
          end
        else
          :ok
        end
      end

      validate fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :email_sender_address) do
          nil ->
            :ok

          address ->
            cond do
              contains_control_char_or_whitespace?(address) ->
                {:error,
                 field: :email_sender_address,
                 message: "must not contain spaces or control characters"}

              not String.contains?(address, "@") ->
                {:error, field: :email_sender_address, message: "must contain @"}

              true ->
                :ok
            end
        end
      end

      validate fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :smtp_relay) do
          nil ->
            :ok

          relay ->
            if contains_control_char_or_whitespace?(relay) do
              {:error,
               field: :smtp_relay, message: "must not contain spaces or control characters"}
            else
              :ok
            end
        end
      end

      # OAuth2 SMTP auth requirements — only enforced when email is enabled
      # AND smtp_auth is oauth2_client_credentials (a stored oauth2 config on
      # a disabled row, or one kept around while smtp_auth is :password, is
      # left alone). The client secret is deliberately NOT checked here —
      # see Alternera.Accounts.Changes.SetEncryptedSecret's "keep on
      # blank" semantics, which make "is a secret currently stored" a
      # question this changeset cannot answer for an upsert against an
      # unloaded row. Alternera.Email.deliver/1 checks it instead, right
      # before it would be used, and fails closed with
      # {:error, :oauth_client_secret_missing}.
      validate fn changeset, _context ->
        if Ash.Changeset.get_attribute(changeset, :email_enabled) and
             Ash.Changeset.get_attribute(changeset, :smtp_auth) == :oauth2_client_credentials do
          token_url = Ash.Changeset.get_attribute(changeset, :oauth_token_url)
          client_id = Ash.Changeset.get_attribute(changeset, :oauth_client_id)
          scope = Ash.Changeset.get_attribute(changeset, :oauth_scope)
          username = Ash.Changeset.get_attribute(changeset, :smtp_username)

          cond do
            blank?(token_url) ->
              {:error,
               field: :oauth_token_url, message: "is required for OAuth2 SMTP authentication"}

            contains_control_char_or_whitespace?(token_url) ->
              {:error,
               field: :oauth_token_url, message: "must not contain spaces or control characters"}

            not valid_https_url?(token_url) ->
              {:error, field: :oauth_token_url, message: "must be an https:// URL with a host"}

            blank?(client_id) ->
              {:error,
               field: :oauth_client_id, message: "is required for OAuth2 SMTP authentication"}

            blank?(scope) ->
              {:error, field: :oauth_scope, message: "is required for OAuth2 SMTP authentication"}

            blank?(username) ->
              {:error,
               field: :smtp_username,
               message: "is required for OAuth2 SMTP authentication (the mailbox address)"}

            true ->
              :ok
          end
        else
          :ok
        end
      end
    end
  end

  policies do
    # Allow system operations (the Alternera.Licensing.Store /
    # Alternera.SystemSettings facades). The web layer authorizes the
    # operator UI action and then writes through the facade with the system
    # actor.
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Not user-facing: forbid everything else
    policy always() do
      forbid_if always()
    end
  end

  attributes do
    attribute :id, :string do
      allow_nil? false
      default "installation"
      primary_key? true
      writable? true
      public? true
      description "Always the literal string \"installation\" — this table has exactly one row."
    end

    attribute :license_key, :string do
      allow_nil? true
      sensitive? true
      public? true
      description "Opaque, signed licence key string (format \"RPL1-…\"), or nil when unset."
    end

    attribute :email_enabled, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether the installation sends email at all. No row ⇒ disabled."
    end

    attribute :smtp_relay, :string do
      allow_nil? true
      public? true
      description "SMTP relay hostname. Required when email_enabled is true."
    end

    attribute :smtp_port, :integer do
      allow_nil? false
      default 587
      public? true
      constraints min: 1, max: 65_535
      description "SMTP relay port."
    end

    attribute :smtp_username, :string do
      allow_nil? true
      public? true
      description "SMTP auth username, or nil for an unauthenticated relay."
    end

    attribute :smtp_password_encrypted, :binary do
      allow_nil? true
      sensitive? true
      public? false
      description "Vault(Cloak AES-GCM)-encrypted SMTP password. NEVER exposed via the API."
    end

    attribute :smtp_tls, :atom do
      allow_nil? false
      default :always
      public? true
      constraints one_of: [:always, :if_available, :never]
      description "STARTTLS policy for the SMTP relay connection."
    end

    attribute :smtp_ssl, :boolean do
      allow_nil? false
      default false
      public? true
      description "Connect to the SMTP relay over implicit TLS (SMTPS) instead of STARTTLS."
    end

    attribute :email_sender_name, :string do
      allow_nil? false
      default "Alternera"
      public? true
      description "Display name outbound mail is sent from."
    end

    attribute :email_sender_address, :string do
      allow_nil? true
      public? true
      description "From address outbound mail is sent from. Required when email_enabled is true."
    end

    attribute :smtp_auth, :atom do
      allow_nil? false
      default :password
      public? true
      constraints one_of: [:password, :oauth2_client_credentials]
      description "SMTP authentication method."
    end

    attribute :oauth_token_url, :string do
      allow_nil? true
      public? true

      description """
      OAuth2 client-credentials token endpoint (https://…). Required when
      smtp_auth is oauth2_client_credentials.
      """
    end

    attribute :oauth_client_id, :string do
      allow_nil? true
      public? true
      description "OAuth2 client id. Required when smtp_auth is oauth2_client_credentials."
    end

    attribute :oauth_scope, :string do
      allow_nil? true
      public? true
      description "OAuth2 scope. Required when smtp_auth is oauth2_client_credentials."
    end

    attribute :oauth_client_secret_encrypted, :binary do
      allow_nil? true
      sensitive? true
      public? false

      description "Vault(Cloak AES-GCM)-encrypted OAuth2 client secret. NEVER exposed via the API."
    end

    attribute :assistant_enabled, :boolean do
      allow_nil? false
      default true
      public? true

      description "Allow the assistant on this installation. Each tenant then switches it on for itself and chooses who may use it; off, no tenant offers it."
    end

    attribute :assistant_retention_days, :integer do
      allow_nil? false
      default 30
      public? true
      constraints min: 1, max: 3650

      description "Conversations unused for this many days are removed, with their messages and key."
    end

    attribute :assistant_backends, :map do
      allow_nil? false
      default %{}
      public? true

      description """
      Non-secret per-backend assistant config keyed by backend id, e.g.
      %{"anthropic_api" => %{"enabled" => true, "model" => "claude-sonnet-5-5"},
      "openai_api" => %{"enabled" => false, "model" => "gpt-5", "base_url" => "https://api.openai.com/v1"},
      "claude_code" => %{"enabled" => true, "working_dir" => "/srv/api", "extra_dirs" => []}}.
      A backend's "shared" => true lets users other than super admins run on it
      in every tenant. The coding agent's "working_dir" and "extra_dirs" are the
      folders it may work in, in super admins' conversations only.
      """
    end

    attribute :assistant_default_backend, :string do
      allow_nil? false
      default "claude_code"
      public? true
      description "The backend a user's new conversations use unless they chose another."
    end

    attribute :assistant_record_tenant_id, :uuid do
      allow_nil? true
      public? true

      description """
      The tenant whose conversations' model calls go through the proxy and are
      recorded as exchanges (`Alternera.AssistantTraffic`); nil records
      none. Only an API backend's calls for a conversation in this tenant are
      recorded, into this tenant.
      """
    end

    attribute :assistant_anthropic_api_key_encrypted, :binary do
      allow_nil? true
      sensitive? true
      public? false

      description "Vault(Cloak AES-GCM)-encrypted Anthropic API key for the assistant. NEVER exposed via the API."
    end

    attribute :assistant_openai_api_key_encrypted, :binary do
      allow_nil? true
      sensitive? true
      public? false

      description "Vault(Cloak AES-GCM)-encrypted OpenAI-compatible API key for the assistant. NEVER exposed via the API."
    end

    attribute :ssrf_allowlist, {:array, :string} do
      allow_nil? false
      default []
      public? true

      description """
      Hosts the installation's operator allowed through the SSRF guard from
      Admin → Allowed addresses, added to the `SSRF_CONNECT_ALLOWLIST` /
      `:ssrf_connect_allowlist` list. Only counts while the `:multi_user`
      licensing gate is on. Read and written only through
      `Alternera.SystemSettings`.
      """
    end

    attribute :database_offline_mode_enabled, :boolean do
      allow_nil? false
      default false
      public? true

      description """
      Whether the installation prepares for its database going away: a health
      check of its own, and tenants may have recordings spooled to disk.
      Read through the snapshot `Alternera.DatabaseOfflineMode`.
      """
    end

    attribute :recording_spool_max_bytes, :integer do
      allow_nil? false
      default 10_737_418_240
      public? true
      constraints min: 104_857_600

      description """
      The room the recording spool may take on each node's disk, in bytes:
      10 GiB unless changed, at least 100 MiB.
      """
    end

    attribute :trusted_roots_dropped_policy, :atom do
      allow_nil? false
      default :flag
      public? true
      constraints one_of: [:flag, :disable]

      description """
      What happens to a root of the host's store that Mozilla's list removes
      (`Alternera.SSL.TrustStore`): `:flag` keeps it trusted, marked
      and raised as a notification; `:disable` turns it off.
      """
    end

    attribute :trusted_roots_removed_list_sha256, :string do
      allow_nil? true
      public? true
      description "SHA-256 of the copy of Mozilla's list of removed roots last applied"
    end

    attribute :trusted_roots_removed_list_applied_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :trusted_roots_check_interval, :atom do
      allow_nil? false
      default :off
      public? true
      constraints one_of: [:off, :daily, :weekly, :monthly]

      description """
      How often the scheduled check downloads Mozilla's list of removed
      roots and applies it when it changed. Counts only while the `:scheduled_trust_updates`
      licensing gate is on.
      """
    end

    attribute :trusted_roots_last_checked_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :trusted_roots_last_check_result, :string do
      allow_nil? true
      public? true
      description "What the last scheduled check found, in a sentence"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :primary_key, [:id]
  end
end
