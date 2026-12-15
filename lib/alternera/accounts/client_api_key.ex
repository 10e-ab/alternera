defmodule Alternera.Accounts.ClientApiKey do
  @moduledoc """
  An API key a client signs in with at a reverse site
  (`Proxy.ApiKeySignIn`), sent as `Authorization: Bearer <key>` or in the
  header the site names.

  A key is `alternera_ck_` and 32 random URL-safe characters (24 bytes). The
  prefix lets a secret scanner recognise a leaked one. Only its SHA-256 is
  stored (`key_hash`): a key carries 192 random bits, so a fast hash is as
  safe as a slow one and costs nothing per request. The key itself is in the
  create action's metadata (`:plaintext_key`), shown once; `key_hint` keeps
  its first characters so a list can tell keys apart.

  A key opens only the reverse door. It signs in while it is active, before
  its `expires_at` (none: no expiry), while its client is active and may
  sign in at the site (`Client.all_reverse_sites`,
  `Client.reverse_site_ids`), and while the tenant is enabled. Deleting a
  key, or changing it, applies on the next request on this node
  (`InvalidateClientAuthCache`, which drops the sign-in cache); other
  nodes keep a cached key for up to `client_api_key_cache_ttl_ms`.

  A person who handles the client's keys (`Landscape.ClientPart`,
  `:handles_keys`) may make keys, phase one out, end one and remove one,
  as an admin may (`Checks.HandlesClientKeys`): replacing a key is a new
  key and `:phase_out` of the old one, which keeps it working for seven
  more days (`phase_out_days/0`); `:end_now` stops it at once and keeps it
  in the list; deleting removes it. Only an admin changes a key in any
  other way. Every change is kept as a version with who made it, the key
  log both see; the hash is left out of the versions.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshPaperTrail.Resource]

  @key_prefix "alternera_ck_"
  @phase_out_days 7
  @hint_length byte_size(@key_prefix) + 4

  postgres do
    table "client_api_keys"
    repo Alternera.Repo

    references do
      reference :client, on_delete: :delete
      reference :tenant, on_delete: :delete
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id, :client_id])
    public_timestamps?(true)
    create_version_on_destroy?(true)

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:actor, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at, :key_hash, :last_used_at])
  end

  code_interface do
    domain Alternera.Accounts
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:client_id, :tenant_id, :name, :expires_at]

      validate Alternera.Accounts.Validations.ClientInTenant

      change fn changeset, _context ->
        key = mint()

        changeset
        |> Ash.Changeset.force_change_attribute(:key_hash, hash(key))
        |> Ash.Changeset.force_change_attribute(:key_hint, hint(key))
        |> Ash.Changeset.after_action(fn _changeset, record ->
          metadata = Map.put(record.__metadata__ || %{}, :plaintext_key, key)
          {:ok, %{record | __metadata__: metadata}}
        end)
      end
    end

    update :update do
      primary? true
      accept [:name, :active, :expires_at]
    end

    update :phase_out do
      description "The key a new one replaces: it keeps working for seven more days, or less when it ends sooner."
      accept []
      require_atomic? false

      change fn changeset, _context ->
        until =
          DateTime.utc_now()
          |> DateTime.add(@phase_out_days * 86_400, :second)
          |> DateTime.truncate(:second)

        case Ash.Changeset.get_data(changeset, :expires_at) do
          %DateTime{} = sooner ->
            if DateTime.compare(sooner, until) == :lt,
              do: changeset,
              else: Ash.Changeset.force_change_attribute(changeset, :expires_at, until)

          nil ->
            Ash.Changeset.force_change_attribute(changeset, :expires_at, until)
        end
      end
    end

    update :end_now do
      description "Stops the key at once; it stays in the list."
      accept []
      require_atomic? false

      change fn changeset, _context ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :expires_at,
          DateTime.truncate(DateTime.utc_now(), :second)
        )
      end
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )

      authorize_if Alternera.Checks.HandlesClientKeys.Create
    end

    # Reading, replacing, ending and removing: an admin, or whoever handles
    # the client's keys. Any other change is the admin's alone.
    policy action([:read, :phase_out, :end_now, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )

      authorize_if Alternera.Checks.HandlesClientKeys
    end

    policy action(:update) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end
  end

  changes do
    change {Alternera.Accounts.Changes.InvalidateClientAuthCache, field: :client_id},
      on: [:create, :update, :destroy]

    change Alternera.Accounts.Changes.KeepRemovedClientApiKey, on: [:destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 100
      description "What the key is for, shown in lists and logs."
    end

    attribute :key_hash, :string do
      allow_nil? false
      sensitive? true
      description "Lower-case hex SHA-256 of the key."
    end

    attribute :key_hint, :string do
      allow_nil? false
      public? true
      description "The key's first characters, to tell keys apart in a list."
    end

    attribute :active, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :expires_at, :utc_datetime do
      allow_nil? true
      public? true
      description "When the key stops signing in; none means never."
    end

    attribute :last_used_at, :utc_datetime do
      allow_nil? true
      public? true
      writable? false

      description "The minute the key last signed a request in, written by `Proxy.ClientUse.Flusher` at most once a minute; none when it never did."
    end

    timestamps()
  end

  relationships do
    belongs_to :client, Alternera.Accounts.Client do
      allow_nil? false
      public? true
    end

    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  identities do
    # Global: a request is signed in by its key alone, before its tenant is
    # checked, so the lookup and the index are on the hash alone.
    identity :unique_key_hash, [:key_hash], all_tenants?: true
  end

  @doc "How many days a replaced key keeps working."
  def phase_out_days, do: @phase_out_days

  @doc "The prefix every key starts with."
  @spec key_prefix() :: String.t()
  def key_prefix, do: @key_prefix

  @doc "The first characters of `key` that `key_hint` keeps, or nil for a shorter text."
  @spec hint(String.t()) :: String.t() | nil
  def hint(key) when is_binary(key) and byte_size(key) >= @hint_length,
    do: binary_part(key, 0, @hint_length)

  def hint(_key), do: nil

  @doc "The stored form of `key`: its lower-case hex SHA-256."
  @spec hash(String.t()) :: String.t()
  def hash(key) when is_binary(key),
    do: :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)

  defp mint, do: @key_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
end
