defmodule Alternera.Pipelines.GitConnection do
  @moduledoc """
  A tenant's git repository, which carries its releases between
  installations: one row per tenant, read and written through
  `Pipelines.GitConnections`. Each environment with a `git_branch` uses a
  branch of it (`docs/ENVIRONMENTS_DESIGN.md`, step 5).

    * `repository` — what `git clone` takes: `https://…`, `ssh://…` or
      `user@host:path`, over a protocol the installation allows
      (`Pipelines.Git.repository_error/1`).
    * `auth` — `ssh_key` (an ssh repository), `token` (an https one, with
      `username`, `git` when blank) or `none` (a public repository).
    * the credential, a private key or a token, Vault-encrypted and
      write-only (`credential` / `clear_credential` on the writes, as
      `Assistant.TenantSettings` takes its keys). Changing `auth`, or moving
      a token's repository to another protocol, host or port, drops the
      stored one unless a new one comes with it: a key is no token, and
      git hands a token to whichever server asks.
    * `known_hosts` — the host keys an ssh repository is checked against,
      in `known_hosts` form. Blank, the first key the host shows is taken
      and stored (`Pipelines.Git`); a write that changes the repository
      and sets none empties it.
    * `poll_interval_seconds` — how often a machine reads the branches of
      the environments it runs, 60 s by default, 15 s to an hour.
    * `frozen_tests` — what a release written to git carries of its frozen
      tests, which hold recorded traffic: `masked` (the default, by the
      tenant's masking rules) or `left_out`.

  Its own table, not columns on `Accounts.Tenant`, so the credential stays
  out of the tenant's version history, export and settings cache. Writes
  need the `environments` licence, as an environment's do; removing the
  connection does not. Only a tenant admin writes it: the credential
  reaches the tenant's code.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Pipelines.Git

  @fields [:repository, :auth, :username, :known_hosts, :poll_interval_seconds, :frozen_tests]

  postgres do
    table "git_connections"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain Alternera.Pipelines
    define :for_tenant
  end

  actions do
    defaults [:read, :destroy]

    read :for_tenant do
      description "The connection of the query's tenant, if any."
      get? true
    end

    create :create do
      primary? true
      accept [:tenant_id | @fields]

      argument :credential, :string do
        allow_nil? true
        sensitive? true
        description "The private key (ssh_key) or token (token)."
      end

      argument :clear_credential, :boolean, allow_nil?: false, default: false

      change fn changeset, _context -> __MODULE__.normalize_known_hosts(changeset) end

      change {Alternera.Accounts.Changes.SetEncryptedSecret,
              value_argument: :credential,
              clear_argument: :clear_credential,
              target_attribute: :credential_encrypted}

      validate &__MODULE__.validate_connection/2
    end

    update :update do
      primary? true
      require_atomic? false
      accept @fields

      argument :credential, :string do
        allow_nil? true
        sensitive? true
        description "A new private key or token. Blank or omitted keeps the stored one."
      end

      argument :clear_credential, :boolean do
        allow_nil? false
        default false
        description "When true, removes the stored credential."
      end

      change &__MODULE__.drop_stale/2

      change {Alternera.Accounts.Changes.SetEncryptedSecret,
              value_argument: :credential,
              clear_argument: :clear_credential,
              target_attribute: :credential_encrypted}

      validate &__MODULE__.validate_connection/2
    end

    update :record_known_hosts do
      description "Stores the host keys a run took from a repository that had none."
      accept [:known_hosts]
    end
  end

  @doc false
  # A changed repository with no host keys given leaves the old host's
  # keys behind; a changed kind of credential leaves the old credential.
  # So does a token's repository moved to another server
  # (`same_server?/2`): git hands a token to whichever host asks for one,
  # so a write that only points the connection elsewhere would send the
  # stored token there. The write that moves it must bring the token
  # again (`credential`, set after this change by `SetEncryptedSecret`).
  # An SSH key stays: the server sees a signature, never the key.
  def drop_stale(changeset, _context) do
    changeset
    |> normalize_known_hosts()
    |> drop_unless_given(:repository, :known_hosts)
    |> then(fn changeset ->
      if Ash.Changeset.changing_attribute?(changeset, :auth) or moved_server?(changeset),
        do: Ash.Changeset.force_change_attribute(changeset, :credential_encrypted, nil),
        else: changeset
    end)
  end

  defp moved_server?(changeset) do
    Ash.Changeset.get_attribute(changeset, :auth) == :token and
      Ash.Changeset.changing_attribute?(changeset, :repository) and
      not same_server?(
        changeset.data.repository,
        Ash.Changeset.get_attribute(changeset, :repository)
      )
  end

  # The same protocol, host and port. A repository whose server cannot be
  # read counts as another one.
  defp same_server?(old, new) when is_binary(old) and is_binary(new) do
    with {:ok, from} <- Git.endpoint(old),
         {:ok, to} <- Git.endpoint(new) do
      Git.protocol(old) == Git.protocol(new) and
        String.downcase(from.host) == String.downcase(to.host) and from.port == to.port
    else
      _other -> false
    end
  end

  defp same_server?(_old, _new), do: false

  # A browser sends a textarea's lines with CRLF, and ssh would read the
  # carriage return as part of the key.
  @doc false
  def normalize_known_hosts(changeset) do
    case Ash.Changeset.get_attribute(changeset, :known_hosts) do
      hosts when is_binary(hosts) ->
        if String.contains?(hosts, "\r"),
          do:
            Ash.Changeset.force_change_attribute(
              changeset,
              :known_hosts,
              String.replace(hosts, ~r/\r\n?/, "\n")
            ),
          else: changeset

      _ ->
        changeset
    end
  end

  defp drop_unless_given(changeset, changed, dropped) do
    if Ash.Changeset.changing_attribute?(changeset, changed) and
         not Ash.Changeset.changing_attribute?(changeset, dropped) do
      Ash.Changeset.force_change_attribute(changeset, dropped, nil)
    else
      changeset
    end
  end

  @doc false
  def validate_connection(changeset, _context) do
    repository = Ash.Changeset.get_attribute(changeset, :repository)
    auth = Ash.Changeset.get_attribute(changeset, :auth)

    cond do
      message = Git.repository_error(repository) ->
        {:error, field: :repository, message: message}

      auth == :ssh_key and Git.protocol(repository) != "ssh" ->
        {:error,
         field: :auth, message: "SSH key needs an ssh repository (ssh://… or user@host:path)"}

      auth == :token and Git.protocol(repository) not in ["https", "http"] ->
        {:error, field: :auth, message: "token needs an https repository"}

      auth != :none and is_nil(Ash.Changeset.get_attribute(changeset, :credential_encrypted)) ->
        {:error,
         field: :credential,
         message: if(auth == :ssh_key, do: "an SSH key is needed", else: "a token is needed")}

      true ->
        :ok
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Writing needs the licence; removing does not, so a lapsed tenant can
    # always take its credential away.
    policy action_type([:create, :update]) do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :environments}
      authorize_if always()
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :repository, :string do
      allow_nil? false
      public? true
      constraints max_length: 2000, trim?: true

      description "The repository, as git clone takes it: https://…, ssh://… or user@host:path."
    end

    attribute :auth, :atom do
      allow_nil? false
      default :ssh_key
      public? true
      constraints one_of: [:ssh_key, :token, :none]
      description "How the repository is reached: an SSH key, a token over https, or nothing."
    end

    attribute :username, :string do
      public? true
      constraints max_length: 200, trim?: true, allow_empty?: false
      description "The username sent with a token; git when blank."
    end

    attribute :credential_encrypted, :binary do
      allow_nil? true
      sensitive? true
      public? false
      description "Vault-encrypted private key or token. Never exposed."
    end

    attribute :known_hosts, :string do
      public? true
      constraints max_length: 20_000, trim?: true, allow_empty?: false

      description "Host keys an ssh repository is checked against; blank takes the first one shown."
    end

    attribute :poll_interval_seconds, :integer do
      allow_nil? false
      default 60
      public? true
      constraints min: 15, max: 3600

      description "How often a machine reads the branches of the environments it runs, in seconds."
    end

    attribute :frozen_tests, :atom do
      allow_nil? false
      default :masked
      public? true
      constraints one_of: [:masked, :left_out]

      description "What a release written to git carries of its frozen tests: masked, or left out."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end
  end

  calculations do
    calculate :has_credential, :boolean, expr(not is_nil(credential_encrypted)) do
      public? true
      description "Whether a key or token is stored."
    end
  end

  identities do
    identity :unique_tenant, [:tenant_id], all_tenants?: true
  end
end
