defmodule Alternera.Accounts.Client do
  @moduledoc """
  Proxy authentication credentials scoped to a tenant.
  Each tenant can have multiple clients with display names shown in logs.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  # Explicit rather than relying on `use Ash.Resource` happening to require it.
  require Logger
  require Ash.Query

  alias Alternera.Partition.UUIDv7

  # How far back the destroy guard looks for traffic. Matches the window of
  # the `total_requests` / `last_used_at` calculations.
  @usage_guard_window_hours 24

  postgres do
    table "clients"
    repo Alternera.Repo

    migration_defaults auth_methods: "nil"

    references do
      # NO ACTION, checked at the end of the statement: a tenant's deletion
      # cascades to its clients and its plans together. `UsagePlan` refuses
      # deleting a plan that is assigned, with the reason.
      reference :usage_plan, on_delete: :nothing
    end
  end

  json_api do
    type "client"

    routes do
      base "/tenants/:tenant_id/clients"
      index :api_read
      get :read

      # A client created with :password among its methods gets a minted
      # password that exists only in the action's metadata, as :update's.
      post :create do
        metadata fn _subject, result, _request ->
          case result.__metadata__[:plaintext_password] do
            nil -> %{}
            password -> %{plaintext_password: password}
          end
        end
      end

      delete :destroy

      # Adding :password to a client that never had one mints a password (see
      # the :update action). It exists only in the action's metadata, so the
      # route must render it or the caller is left with password auth
      # enabled and no password — the :generate precedent on
      # SSL.ProxyClientCertificate.
      patch :update do
        metadata fn _subject, result, _request ->
          case result.__metadata__[:plaintext_password] do
            nil -> %{}
            password -> %{plaintext_password: password}
          end
        end
      end

      patch :regenerate do
        route "/:id/regenerate"

        metadata fn _subject, result, _request ->
          %{plaintext_password: result.__metadata__[:plaintext_password]}
        end
      end
    end

    default_fields [
      :id,
      :username,
      :display_name,
      :active,
      :auth_methods,
      :auth_match,
      :groups,
      :token_scopes,
      :all_reverse_sites,
      :reverse_site_ids,
      :allowed_networks,
      :pipelines_may_act_as,
      :mock_version,
      :spy_version,
      :environment_id,
      :inserted_at,
      :updated_at
    ]
  end

  code_interface do
    domain Alternera.Accounts
    define :create
    define :regenerate
    define :update
    define :read
    define :destroy
  end

  actions do
    defaults [:read]

    read :api_read do
      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      # Refuse to delete a client that served traffic recently.
      #
      # Deliberately NOT "has this client ever served a request". Every read of
      # a traffic table carries a real time range: `http_exchanges` has no
      # index on `client_id`, so an existence probe that finds nothing
      # reads every row in its window. Bounded only by the client's own
      # creation, that window grew with the identity's age — 18s on the
      # load-test tenant, past the 15s checkout timeout, which 500ed identity
      # rotation and failed the mtls load runs in setup.
      #
      # The window is the same 24 hours the client's usage calculations
      # report, so the guard refuses exactly the clients the UI shows as used.
      change fn changeset, _context ->
        client = changeset.data
        client_id = client.id
        tenant_id = client.tenant_id

        used? = used_recently?(client_id, tenant_id, client.inserted_at)

        if used? do
          # Served traffic inside the window: deactivate, do not delete
          Ash.Changeset.add_error(
            changeset,
            "Cannot delete client that served traffic in the last " <>
              "#{@usage_guard_window_hours} hours. Please disable it instead."
          )
        else
          delete_ip_addresses(changeset)
        end
      end

      change Alternera.Accounts.Changes.KeepDeletedClientPairs
    end

    # Deletes a minted test identity whether or not it served traffic.
    #
    # Only the test API's identity rotation calls this. Those identities are
    # fixtures, re-minted on every run, so the `:destroy` guard protects
    # nothing for them — and asking it once per leftover identity, on the
    # load-test tenant, cost seconds a check during a sweep. It reads no
    # traffic table at all. The recorded exchanges are kept either way:
    # `http_exchanges` has no foreign key to this table.
    destroy :destroy_minted_test_identity do
      require_atomic? false

      change fn changeset, _context -> delete_ip_addresses(changeset) end
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :display_name,
        :active,
        :auth_methods,
        :auth_match,
        :groups,
        :token_scopes,
        :all_reverse_sites,
        :reverse_site_ids,
        :allowed_networks,
        :usage_plan_id,
        :test_control_headers,
        :relay_client_address,
        :pipelines_may_act_as,
        :mock_version,
        :spy_version,
        :environment_id
      ]

      change fn changeset, _context ->
        auth_methods = Ash.Changeset.get_attribute(changeset, :auth_methods) || []

        if :password in auth_methods do
          # Password is one of the selected auth methods: generate username and password
          username = "client_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}"
          password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)

          changeset
          |> Ash.Changeset.change_attribute(:username, username)
          |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
          |> Ash.Changeset.set_context(%{plaintext_password: password})
        else
          # Password is not a selected auth method: generate username that matches
          # the pattern but no real password.
          username = "client_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}"

          changeset
          |> Ash.Changeset.change_attribute(:username, username)
          |> Ash.Changeset.change_attribute(:password_hash, "not_used")
        end
      end

      # Make plaintext password available in metadata (only when :password is a
      # selected auth method)
      change fn changeset, _context ->
        auth_methods = Ash.Changeset.get_attribute(changeset, :auth_methods) || []

        if :password in auth_methods do
          context = changeset.context || %{}

          case Map.get(context, :plaintext_password) do
            nil ->
              changeset

            password ->
              Ash.Changeset.after_action(changeset, fn _changeset, result ->
                metadata = Map.put(result.__metadata__ || %{}, :plaintext_password, password)
                {:ok, %{result | __metadata__: metadata}}
              end)
          end
        else
          changeset
        end
      end
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :display_name,
        :active,
        :auth_methods,
        :auth_match,
        :groups,
        :token_scopes,
        :all_reverse_sites,
        :reverse_site_ids,
        :allowed_networks,
        :usage_plan_id,
        :test_control_headers,
        :relay_client_address,
        :pipelines_may_act_as,
        :mock_version,
        :spy_version,
        :environment_id
      ]

      # Password lifecycle, kept symmetric so a password is only ever usable
      # while :password is a selected method:
      #
      #   * removing :password retires the hash to the "not_used" sentinel.
      #     Leaving the old hash in place would silently REACTIVATE that
      #     forgotten (or compromised) password if :password were re-added
      #     later — verify_from_database/2 gates only on membership + hash
      #     match, so the admin gets no signal it is not a fresh credential.
      #   * adding :password to a client holding the sentinel mints a real
      #     password, exactly like :regenerate, revealed once via metadata.
      #
      # Never mint when :password was already effective with a real hash —
      # that would rotate a live password on an unrelated edit.
      change fn changeset, _context ->
        new_methods = Ash.Changeset.get_attribute(changeset, :auth_methods) || []
        previous_hash = changeset.data.password_hash

        cond do
          :password not in new_methods and previous_hash != "not_used" ->
            Ash.Changeset.change_attribute(changeset, :password_hash, "not_used")

          :password in new_methods and previous_hash == "not_used" ->
            password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)

            changeset
            |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
            # Optimistic lock on the hash we based the mint decision on:
            # `previous_hash` is a pre-update snapshot, so two concurrent
            # updates that both add :password would both mint, both hand
            # their caller a "shown once" password, and only the last write
            # would persist — leaving the other client holding a credential
            # that silently never verifies. This makes the loser fail loudly
            # (stale record) instead.
            |> Ash.Changeset.filter(Ash.Expr.expr(password_hash == ^previous_hash))
            |> Ash.Changeset.set_context(%{plaintext_password: password})
            |> Ash.Changeset.after_action(fn _changeset, result ->
              metadata = Map.put(result.__metadata__ || %{}, :plaintext_password, password)
              {:ok, %{result | __metadata__: metadata}}
            end)

          true ->
            changeset
        end
      end
    end

    update :regenerate do
      accept []
      require_atomic? false

      change fn changeset, _context ->
        # Generate new password
        password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)

        changeset
        |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
        |> Ash.Changeset.set_context(%{plaintext_password: password})
      end

      # Make plaintext password available in metadata
      change fn changeset, _context ->
        context = changeset.context || %{}

        case Map.get(context, :plaintext_password) do
          nil ->
            changeset

          password ->
            Ash.Changeset.after_action(changeset, fn _changeset, result ->
              metadata = Map.put(result.__metadata__ || %{}, :plaintext_password, password)
              {:ok, %{result | __metadata__: metadata}}
            end)
        end
      end
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actor bypass for internal operations (admin LiveViews)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can manage all clients
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Compiled client version pinning (mock_version/spy_version) is a
    # licensed feature. `:create` and `:update` both accept these fields
    # alongside free-tier fields (display_name, active, auth_methods,
    # auth_match), so this only engages when a pinned-version field is
    # actually changing to a non-default (non-nil) value — clearing a pin
    # back to nil stays free, so a downgraded install can unpin. This is an
    # EXTRA gate on top of the tenant-admin role policy below.
    policy [
      action_type([:create, :update]),
      {Alternera.Policies.ChangingAnyAttribute, attributes: [:mock_version, :spy_version]}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :compiled_clients}
      authorize_if always()
    end

    # Running a client's requests in an environment is licensed, but
    # for the tenant's built-in Saved one; clearing it back to none stays
    # free.
    policy [
      action_type([:create, :update]),
      {Alternera.Policies.ChangingAnyAttribute, attributes: [:environment_id]}
    ] do
      forbid_unless Alternera.Policies.EnvironmentAllowed
      authorize_if always()
    end

    # Letting a client assert the end client's address belongs to the
    # licensed secure relay. The clients tab gated the switch; the
    # JSON:API and MCP reached it without the licence. Turning it off stays
    # free, so a lapsed installation can still turn it off.
    policy [
      action_type([:create, :update]),
      {Alternera.Policies.ChangingAnyAttribute, attributes: [:relay_client_address]}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :secure_relay}
      authorize_if always()
    end

    # Letting pipelines call the forward side as this client lends the client's
    # reach (its forward-side pipelines, its allowed hosts, its attribution)
    # to whoever writes a pipeline, so only a tenant admin may change the
    # grant. A developer manages clients otherwise.
    policy [
      action_type([:create, :update]),
      changing_attributes(:pipelines_may_act_as)
    ] do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end

    # Tenant admins can manage clients in their tenant
    policy always() do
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
    # Before the cache invalidation below, so a refused entry stops the write.
    change Alternera.Accounts.Changes.NormalizeAllowedNetworks, on: [:create, :update]

    change {Alternera.Accounts.Changes.BroadcastClientLimitsChanged,
            attributes: [:usage_plan_id]},
           on: [:create, :update, :destroy]

    # Disabling, deleting, regenerating a password or editing a client must
    # take effect on the next request, not up to auth_cache_ttl_ms later.
    # :regenerate is an update action, so it is covered by :update. A new
    # client is in no cache, but the copy that signs clients in while the
    # database is away has to learn of it (`Proxy.SignInCopy`).
    change {Alternera.Accounts.Changes.InvalidateClientAuthCache, field: :id},
      on: [:create, :update, :destroy]

    # ProxyClientCertStore entries denormalize `active`, `auth_methods`, and
    # `auth_match` (feature 029, data-model.md §4), so a deactivated/deleted
    # client (or a change to auth_methods/auth_match) must stop being
    # served stale to cert-handshake matching just like the auth cache above.
    # This fires unconditionally on :update (any attribute change), so it
    # covers auth_methods/auth_match edits too. :regenerate is covered by
    # :update.
    change Alternera.SSL.Changes.RefreshProxyClientCertStore,
      on: [:update, :destroy]
  end

  validations do
    validate {Alternera.Accounts.Validations.UsagePlanInTenant, attributes: [:usage_plan_id]},
      on: [:create, :update]

    validate Alternera.Accounts.Validations.EnvironmentInTenant, on: [:create, :update]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # Allow reads without tenant context for authentication
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :username, :string do
      allow_nil? false
      public? true
      constraints match: ~r/^client_[a-f0-9]{16}$/
      description "Unique username for proxy authentication"
    end

    attribute :display_name, :string do
      allow_nil? false
      public? true
      constraints max_length: 100
      description "Display name shown in logs instead of user email"
    end

    attribute :password_hash, :string do
      allow_nil? false
      sensitive? true
      description "Bcrypt hashed password"
    end

    attribute :active, :boolean do
      allow_nil? false
      default true
      public? true
      description "Whether these credentials are active"
    end

    attribute :auth_methods, {:array, :atom} do
      allow_nil? false
      default [:password]
      public? true
      constraints items: [one_of: [:password, :api_key, :jwt, :client_cert, :ip]]

      description """
      How this client proves who it is, at both doors
      (`Accounts.SignInMethods`): :password (basic auth credentials, forward
      proxy port), :api_key (its API keys, and the tenant's tokens minted
      from one, at reverse sites and the token endpoint), :jwt (a trusted
      issuer's token for one of its subjects, at reverse sites),
      :client_cert (an access certificate bound to this client, at both) and
      :ip (one of its reserved addresses, at the forward port and at reverse
      sites that accept the client address). Each door checks the methods it
      can; `auth_match` says how they combine. None means the client signs in
      nowhere.
      """
    end

    attribute :auth_match, :atom do
      allow_nil? false
      default :any
      public? true
      constraints one_of: [:any, :all]

      description """
      How the selected `auth_methods` combine at each door: :any means one
      method the door can check signs the client in (logical OR); :all means
      every selected method the door can check must pass AND resolve to the
      same client (logical AND). :api_key and :jwt share the
      Authorization header, so under :all they count as one: either.
      """
    end

    attribute :groups, {:array, :string} do
      allow_nil? false
      default []
      public? true

      constraints max_length: 32,
                  items: [match: ~r/^[a-z0-9][a-z0-9._-]{0,63}$/, max_length: 64]

      description """
      The groups this client belongs to: names the tenant chooses, each
      lower-case letters, digits, `.`, `_` and `-`, starting with a letter or
      digit, at most 64 characters; at most 32 groups. A pipeline's
      `client_group` condition matches a request whose client is in the
      group it names. Spaces around a name are trimmed; a name in any other
      form is refused, not rewritten.
      """
    end

    attribute :token_scopes, {:array, :string} do
      allow_nil? false
      default []
      public? true

      constraints max_length: 32,
                  items: [match: ~r/^[\x21\x23-\x5B\x5D-\x7E]{1,128}$/, max_length: 128]

      description """
      The scopes the tenant's token endpoint may grant this client, at
      most 32, each 1 to 128 printable characters with no space, `"` or
      `\\`. A token request that names no scope gets all of them; one
      that names a scope not listed is refused (`invalid_scope`). A
      pipeline's access block and `client_scope` condition read the scopes
      of a token that signed the client in.
      """
    end

    attribute :all_reverse_sites, :boolean do
      allow_nil? false
      default false
      public? true

      description """
      Whether this client's API keys sign in at every reverse site of the
      tenant that accepts sign-in. Off: only at the sites in
      `reverse_site_ids`.
      """
    end

    attribute :reverse_site_ids, {:array, :uuid} do
      allow_nil? false
      default []
      public? true
      constraints max_length: 100

      description """
      The reverse sites this client's API keys sign in at, when
      `all_reverse_sites` is off. An id that names no site of the tenant
      opens nothing.
      """
    end

    attribute :allowed_networks, {:array, :string} do
      allow_nil? false
      default []
      public? true
      constraints max_length: 32

      description """
      The networks this client may call from, "Only from" in the
      client form: IP addresses or CIDR
      blocks (`203.0.113.0/24`, `2001:db8::/32`), at most 32. Empty, the
      user may call from anywhere. Set, a request whose client address is in
      none of them is refused with 403 after the client signed in, by any
      method, at a reverse site, at the forward proxy port and at the
      tenant's token endpoint. A block is a restriction only: unlike a
      reserved IP address it never signs anyone in, so two clients may name
      the same network. Entries are stored in canonical form.
      """
    end

    attribute :test_control_headers, :boolean do
      allow_nil? false
      default false
      public? true

      description """
      Whether requests authenticated as this client may carry the
      ALTERNERA-TEST-CREATE, ALTERNERA-TEST-UPDATE and
      ALTERNERA-TEST-DELETE headers, which create, overwrite and delete
      the tenant's tests from a request. Off by default. The tenant's own
      switches for those headers must be on as well; this flag only opts
      this client in.
      """
    end

    attribute :relay_client_address, :boolean do
      allow_nil? false
      default false
      public? true

      description """
      Whether this client may assert the end client's address when it
      connects as a relay (`rpsr/1`). Without it the address the proxy
      observes is recorded. Off by default.
      """
    end

    attribute :pipelines_may_act_as, :boolean do
      allow_nil? false
      default false
      public? true
      description "Lets pipelines' Request steps call the forward side as this client."
    end

    attribute :mock_version, :integer do
      allow_nil? true
      public? true

      description "Override compiled mock version: nil=tenant default, 0=interpreted, N=specific version"
    end

    attribute :spy_version, :integer do
      allow_nil? true
      public? true

      description "Override compiled spy version: nil=tenant default, 0=interpreted, N=specific version"
    end

    # A plain id, not a `belongs_to`: `Testing.Environment` sits in a
    # boundary above Accounts. The foreign key (on delete set null) is in
    # the migration; `EnvironmentInTenant` keeps it to the client's tenant.
    attribute :environment_id, :uuid do
      allow_nil? true
      public? true

      description "The environment this client's requests run in, on both doors; it wins over a reverse site's. Empty: the site's, or none."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :http_exchanges, Alternera.Proxy.HttpExchange
    has_many :ip_addresses, Alternera.Accounts.ProxyIpAddress
    has_many :client_certificates, Alternera.SSL.ProxyClientCertificate
    has_many :api_keys, Alternera.Accounts.ClientApiKey

    belongs_to :usage_plan, Alternera.Accounts.UsagePlan do
      allow_nil? true
      public? true
      attribute_writable? true

      description "The usage plan this client's requests are counted against, at the forward door and at every reverse site. Empty: the site's default plan applies at a reverse site, and none at the forward door."
    end
  end

  calculations do
    # Usage statistics over the last @usage_window_hours, NOT since the
    # beginning of time.
    #
    # These were Ash aggregates (`count`/`max` over :http_exchanges), which
    # generate a subquery with no bound — and `http_exchanges` is partitioned
    # with no index on `client_id`, so loading them scanned every
    # partition the tenant owns. `ProxyIpAddress` carries the identical pair
    # and was already converted for the identical reason (13.4s + 14.2s over
    # 3.8M rows, against 4ms bounded); the clients tab computes the same
    # numbers with the same bound in `fetch_client_stats/1`, and labels
    # them "Requests (24h)".
    #
    # Aggregates cannot be protected by
    # `Alternera.Proxy.Preparations.RequireTimeRange` — they never run a
    # read action — which is precisely why they must not exist over a traffic
    # relationship.
    calculate :total_requests, :integer do
      description "HTTP requests made by this client in the last 24 hours"
      public? true
      calculation fn records, _opts -> usage_stats(records, "COUNT(*)", 0) end
    end

    calculate :last_used_at, :utc_datetime_usec do
      description "Most recent request by this client within the last 24 hours"
      public? true
      calculation fn records, _opts -> usage_stats(records, "MAX(requested_at)", nil) end
    end
  end

  identities do
    identity :unique_username, [:username]

    # A display name names one client in its tenant (attribute multitenancy
    # puts `tenant_id` in the index). An export carries a step's client
    # by this name, and an import into another tenant finds the client by it
    # (`ExportImport.Importer`, `Pipelines.Triggers.Transfer`), so two clients
    # of one name would leave the step pointing at neither. Exact match, as
    # those lookups are.
    identity :unique_display_name, [:display_name] do
      message "another client in this tenant already has this name"
    end
  end

  @doc """
  The active clients of `tenant_id` that carry the `pipelines_may_act_as`
  grant, ordered by display name. A disabled tenant has none. These are the
  identities a Request step may name.

  Read with the system actor, as the authenticator reads its clients, and
  never cached: a revoked grant or a deactivated user is gone on the next
  call. A failed read is logged and answers `[]`, so nothing is offered that
  could not be confirmed.
  """
  @spec granted_clients(binary() | nil) :: [t()]
  def granted_clients(tenant_id) when is_binary(tenant_id) do
    __MODULE__
    |> Ash.Query.filter(
      tenant_id == ^tenant_id and active == true and pipelines_may_act_as == true and
        tenant.disabled == false
    )
    |> Ash.Query.sort(display_name: :asc, id: :asc)
    |> Ash.read(actor: Alternera.SystemActor.new())
    |> case do
      {:ok, users} ->
        users

      {:error, error} ->
        Logger.error(
          "Could not read the granted clients of tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  rescue
    error ->
      Logger.error(
        "Could not read the granted clients of tenant #{inspect(tenant_id)}: " <>
          Exception.message(error)
      )

      []
  end

  def granted_clients(_tenant_id), do: []

  @doc """
  The client `client_id` when it belongs to `tenant_id`, is active and
  carries the `pipelines_may_act_as` grant: `{:ok, user}`. A missing user,
  another tenant's user, an inactive or ungranted user, a disabled tenant and
  a failed read (logged) all answer `{:error, :not_found}`; the caller cannot
  tell them apart and must not.
  """
  @spec fetch_granted_client(binary() | nil, binary() | nil) ::
          {:ok, t()} | {:error, :not_found}
  def fetch_granted_client(tenant_id, client_id)
      when is_binary(tenant_id) and is_binary(client_id) do
    __MODULE__
    |> Ash.Query.filter(
      id == ^client_id and tenant_id == ^tenant_id and active == true and
        pipelines_may_act_as == true and tenant.disabled == false
    )
    |> Ash.Query.limit(1)
    |> Ash.read(actor: Alternera.SystemActor.new())
    |> case do
      {:ok, [user | _]} ->
        {:ok, user}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Could not read granted client #{client_id} (tenant #{tenant_id}), " <>
            "refusing: #{inspect(error)}"
        )

        {:error, :not_found}
    end
  rescue
    error ->
      Logger.error(
        "Could not read granted client #{inspect(client_id)} " <>
          "(tenant #{inspect(tenant_id)}), refusing: #{Exception.message(error)}"
      )

      {:error, :not_found}
  end

  def fetch_granted_client(_tenant_id, _client_id), do: {:error, :not_found}

  @doc """
  The client `client_id` when it belongs to `tenant_id` and is
  active, in an enabled tenant, granted to pipelines or not: `{:ok, user}`.
  Only for a call made as the client an exchange itself signed in as (an
  Async step's run, `Proxy.ForwardCall`'s `:as_own_user`), whose id comes
  from that exchange and never from a setting; a pipeline that chooses a
  user to act as uses `fetch_granted_client/2`. Anything else, a failed
  read included (logged), is `{:error, :not_found}`.
  """
  @spec fetch_active_client(binary() | nil, binary() | nil) ::
          {:ok, t()} | {:error, :not_found}
  def fetch_active_client(tenant_id, client_id)
      when is_binary(tenant_id) and is_binary(client_id) do
    __MODULE__
    |> Ash.Query.filter(
      id == ^client_id and tenant_id == ^tenant_id and active == true and
        tenant.disabled == false
    )
    |> Ash.Query.limit(1)
    |> Ash.read(actor: Alternera.SystemActor.new())
    |> case do
      {:ok, [user | _]} ->
        {:ok, user}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Could not read client #{client_id} (tenant #{tenant_id}), " <>
            "refusing: #{inspect(error)}"
        )

        {:error, :not_found}
    end
  rescue
    error ->
      Logger.error(
        "Could not read client #{inspect(client_id)} " <>
          "(tenant #{inspect(tenant_id)}), refusing: #{Exception.message(error)}"
      )

      {:error, :not_found}
  end

  def fetch_active_client(_tenant_id, _client_id), do: {:error, :not_found}

  @usage_window_hours 24

  # Per-client usage over the last @usage_window_hours, in record order. Both
  # bounds are load-bearing: `tenant_id` because the PK is (tenant_id, id),
  # and the `id` lower bound because ids are UUIDv7 and that is what prunes
  # partitions. Mirrors ProxyIpAddress.usage_stats/3.
  defp usage_stats([], _aggregate, _default), do: []

  defp usage_stats(records, aggregate, default) do
    ids = records |> Enum.map(& &1.id) |> Enum.filter(&is_binary/1) |> Enum.uniq()
    tenant_ids = records |> Enum.map(& &1.tenant_id) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    cond do
      ids == [] ->
        Enum.map(records, fn _ -> default end)

      tenant_ids == [] ->
        # Never silently report zero usage: without a tenant the query would
        # have to cross every tenant's partitions, which is the thing this
        # exists to avoid.
        Logger.warning(
          "[Client] usage calculation skipped: :tenant_id was not selected on the " <>
            "#{length(records)} loaded record(s); select it to get usage stats"
        )

        Enum.map(records, fn _ -> default end)

      true ->
        by_id = query_usage(ids, tenant_ids, aggregate)
        Enum.map(records, fn record -> Map.get(by_id, record.id, default) end)
    end
  end

  defp query_usage(ids, tenant_ids, aggregate) do
    sql = """
    SELECT client_id, #{aggregate}
    FROM http_exchanges
    WHERE tenant_id = ANY($1::uuid[])
      AND client_id = ANY($2::uuid[])
      AND id >= $3::uuid
      AND simulation_run_id IS NULL
    GROUP BY client_id
    """

    window_start =
      DateTime.utc_now()
      |> DateTime.add(-@usage_window_hours, :hour)
      |> UUIDv7.from_datetime()
      |> dump_uuid!()

    params = [Enum.map(tenant_ids, &dump_uuid!/1), Enum.map(ids, &dump_uuid!/1), window_start]

    case Alternera.Repo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn [user_id_binary, value] ->
          {:ok, user_id} = Ecto.UUID.load(user_id_binary)
          {user_id, value}
        end)

      {:error, error} ->
        Logger.error("[Client] usage query failed: #{inspect(error)}")
        %{}
    end
  end

  defp dump_uuid!(value) do
    {:ok, binary} = Ecto.UUID.dump(to_string(value))
    binary
  end

  # A client's IP addresses go with it.
  #
  # `strategy` and the logged status are both load-bearing: with the
  # atomic-only default, adding any non-atomic change to ProxyIpAddress's
  # destroy makes this match no strategy and delete NOTHING, and without the
  # status check the failure is invisible — the client is destroyed, their IP
  # rows survive with a dangling client_id, and the auth cache reloads
  # them.
  defp delete_ip_addresses(changeset) do
    %{id: client_id, tenant_id: tenant_id} = changeset.data

    result =
      Alternera.Accounts.ProxyIpAddress
      |> Ash.Query.new()
      |> Ash.Query.do_filter(client_id: client_id)
      |> Ash.bulk_destroy(:destroy, %{},
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id,
        strategy: [:atomic, :atomic_batches, :stream],
        return_errors?: true
      )

    case result.status do
      :success ->
        changeset

      status ->
        Logger.error(
          "Failed to delete IP addresses of client #{client_id} " <>
            "(status #{inspect(status)}, #{result.error_count} errors): " <>
            inspect(result.errors)
        )

        Ash.Changeset.add_error(
          changeset,
          "Could not delete this client's IP addresses. Please try again."
        )
    end
  end

  # Existence check behind the destroy guard, bounded on both sides.
  #
  # `http_exchanges` is LIST (tenant_id) and sub-partitioned RANGE (id) over
  # UUIDv7 ids, so the `id` bounds are what prune partitions; `created_at`
  # states the same rule on the column it is about. The lower bound never
  # reaches before the client existed (no exchange predates the client that
  # authenticated it), less a minute of slack for clock skew between nodes;
  # the upper bound keeps the pre-created future partitions out of the plan.
  defp used_recently?(client_id, tenant_id, inserted_at) do
    now = DateTime.utc_now()
    window_start = DateTime.add(now, -@usage_guard_window_hours * 3600, :second)

    window_start =
      case inserted_at do
        %DateTime{} -> Enum.max([inserted_at, window_start], DateTime)
        nil -> window_start
      end

    since = DateTime.add(window_start, -60, :second)

    until = DateTime.add(now, 60, :second)
    since_id = UUIDv7.from_datetime(since)
    until_id = UUIDv7.upper_bound(until)

    Alternera.Proxy.HttpExchange
    |> Ash.Query.new()
    |> Ash.Query.filter(
      client_id == ^client_id and id >= ^since_id and id <= ^until_id and
        created_at >= ^since and created_at <= ^until
    )
    |> Ash.Query.select([:id])
    |> Ash.Query.limit(1)
    |> Ash.read!(actor: Alternera.SystemActor.new(), tenant: tenant_id)
    |> Enum.any?()
  end
end
