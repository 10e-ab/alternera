defmodule Alternera.Accounts.ClientApiKey do
  @moduledoc """
  An API key a client signs in with at a reverse site
  (`Proxy.ApiKeySignIn`), sent as `Authorization: Bearer <key>` or in the
  header the site names.

  A key is `alternera_ck_` and 32 random URL-safe characters (24 bytes). The
  prefix lets a secret scanner recognise a leaked one. Only a hash is stored
  (`key_hash`), an HMAC under a key of the server's that is not in the
  database (`Accounts.ClientKeyHash`), which costs next to nothing per
  request. The key itself is in the
  create action's metadata (`:plaintext_key`), shown once; `key_hint` keeps
  its first characters so a list can tell keys apart.

  A key may also be a client ID and secret the client already has from
  another platform (`:add_existing`), so that its requests need not change
  when an API moves here: `existing_client_id` holds the ID, and `key_hash`
  is `pair_hash/3` over the tenant, the ID and the secret, so the same pair
  may be used in two tenants. Such a pair is presented in two headers and
  signs in at a site that accepts the `:client_secret` method; the secret is
  never shown again, not even once. Its secret was made elsewhere, so it must
  be at least 16 characters long: a request from a blocked address may still
  try it. It cannot be replaced
  here, only turned off, ended or removed, and only an admin adds one.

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

  alias Alternera.Accounts.ClientKeyHash

  @key_prefix "alternera_ck_"
  @phase_out_days 7
  @min_secret_length 16
  @max_secret_length 500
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

    ignore_attributes([
      :inserted_at,
      :updated_at,
      :key_hash,
      :digest_encrypted,
      :last_used_at
    ])
  end

  code_interface do
    domain Alternera.Accounts
    define :create
    define :add_existing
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
        |> put_hash(ClientKeyHash.digest(key))
        |> Ash.Changeset.force_change_attribute(:key_hint, hint(key))
        |> Ash.Changeset.after_action(fn _changeset, record ->
          metadata = Map.put(record.__metadata__ || %{}, :plaintext_key, key)
          {:ok, %{record | __metadata__: metadata}}
        end)
      end
    end

    create :add_existing do
      description "A client ID and secret the client already has from another platform; only a hash of the pair is stored."
      accept [:client_id, :tenant_id, :name, :expires_at, :existing_client_id]

      # Its length is checked below, not by a constraint, whose error would
      # quote the secret.
      argument :secret, :string do
        allow_nil? false
        sensitive? true
      end

      validate present(:existing_client_id)
      validate Alternera.Accounts.Validations.ClientInTenant

      change fn changeset, _context ->
        id = Ash.Changeset.get_attribute(changeset, :existing_client_id)
        tenant_id = changeset.tenant || Ash.Changeset.get_attribute(changeset, :tenant_id)
        secret = Ash.Changeset.get_argument(changeset, :secret)

        cond do
          not (is_binary(id) and is_binary(secret) and is_binary(tenant_id)) ->
            changeset

          String.length(secret) not in @min_secret_length..@max_secret_length ->
            Ash.Changeset.add_error(changeset,
              field: :secret,
              message: "must be #{@min_secret_length} to #{@max_secret_length} characters"
            )

          true ->
            changeset
            |> put_hash(pair_digest(tenant_id, id, secret))
            |> Ash.Changeset.force_change_attribute(:key_hint, id)
        end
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

    policy action(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )

      authorize_if Alternera.Checks.HandlesClientKeys.Create
    end

    # Reading, replacing, ending and removing: an admin, or whoever handles
    # the client's keys. Any other change is the admin's alone.
    policy action([:read, :phase_out, :end_now, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )

      authorize_if Alternera.Checks.HandlesClientKeys
    end

    policy action([:update, :add_existing]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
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
      description "The key's hash under the server's key (`Accounts.ClientKeyHash`)."
    end

    attribute :digest_encrypted, :binary do
      sensitive? true

      description "The key's SHA-256, encrypted, from which its hash is made again when the server's key is replaced."
    end

    attribute :key_hint, :string do
      allow_nil? false
      public? true

      description "The key's first characters, to tell keys apart in a list; the client ID of an existing client ID and secret."
    end

    attribute :existing_client_id, :string do
      allow_nil? true
      public? true
      constraints min_length: 1, max_length: 255

      description "The client ID of a client ID and secret from another platform; empty for a key made here."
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
    identity :unique_key_hash, [:key_hash],
      all_tenants?: true,
      message: "is already in use"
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

  @doc "The stored form of `key` (`ClientKeyHash.stored/1`)."
  @spec hash(String.t()) :: String.t()
  def hash(key), do: key |> ClientKeyHash.digest() |> ClientKeyHash.stored()

  @doc "Every form `key` may be stored in, `hash/1` first (`ClientKeyHash.candidates/1`)."
  @spec hashes(String.t()) :: [String.t(), ...]
  def hashes(key), do: key |> ClientKeyHash.digest() |> ClientKeyHash.candidates()

  @doc "The stored form of the existing client ID `id` and `secret` in tenant `tenant_id`."
  @spec pair_hash(String.t(), String.t(), String.t()) :: String.t()
  def pair_hash(tenant_id, id, secret),
    do: tenant_id |> pair_digest(id, secret) |> ClientKeyHash.stored()

  @doc "Every form such a pair may be stored in, `pair_hash/3` first."
  @spec pair_hashes(String.t(), String.t(), String.t()) :: [String.t(), ...]
  def pair_hashes(tenant_id, id, secret),
    do: tenant_id |> pair_digest(id, secret) |> ClientKeyHash.candidates()

  # Over all three, each with its length, so no other split of the same text
  # hashes alike.
  defp pair_digest(tenant_id, id, secret) do
    ["client_secret", tenant_id, id, secret]
    |> Enum.map_join(&"#{byte_size(&1)}:#{&1}")
    |> ClientKeyHash.digest()
  end

  defp put_hash(changeset, digest) do
    changeset
    |> Ash.Changeset.force_change_attribute(:key_hash, ClientKeyHash.stored(digest))
    |> Ash.Changeset.force_change_attribute(:digest_encrypted, ClientKeyHash.seal(digest))
  end

  @doc "The shortest secret `:add_existing` takes."
  @spec min_secret_length() :: pos_integer()
  def min_secret_length, do: @min_secret_length

  @doc "Whether `key` is a client ID and secret from another platform."
  @spec existing?(map()) :: boolean()
  def existing?(key), do: is_binary(key.existing_client_id)

  defp mint, do: @key_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
end
