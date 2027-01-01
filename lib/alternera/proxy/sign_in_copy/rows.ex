defmodule Alternera.Proxy.SignInCopy.Rows do
  @moduledoc """
  What `Alternera.Proxy.SignInCopy` holds and how it is read from the
  database: for each kind of row its table, its fields and the entries the
  copy looks it up by.

  Credentials are held as the database holds them: a password, a client's key
  and an API key as their hashes, a signing key encrypted with the
  installation's key. Rows are plain maps of the fields named here, so that
  one can be sent to another node that runs other code during a deploy.
  """

  import Ecto.Query

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.Client
  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Accounts.ClientJwtSubject
  alias Alternera.Accounts.ProxyIpAddress
  alias Alternera.Accounts.RemovedClientApiKey
  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.Token
  alias Alternera.Accounts.TokenSigningKey
  alias Alternera.Accounts.TrustedIssuer
  alias Alternera.Accounts.User
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.HeaderUtils
  alias Alternera.Repo

  @typedoc """
  What is read at once: everything, or what one change can have touched. A
  tenant's is its own row, and a client's is the client with its keys,
  addresses and subjects. A deleted tenant's is everything that was its own.
  """
  @type scope ::
          :all
          | {:client
             | :tenant
             | :deleted_tenant
             | :issuer
             | :user
             | :sessions
             | :signing_keys
             | :site
             | :environment
             | :auth_profile, String.t()}

  @typedoc "An ETS object of the copy: a row, or what a row is found by."
  @type object :: {{atom(), term()}, map()} | {{:by, atom(), term()}, String.t()}

  @read_timeout_ms 15_000

  @fields %{
    tenant: {Tenant, [:id, :name, :slug, :disabled, :access_token_lifetime_s]},
    client:
      {Client,
       [
         :id,
         :tenant_id,
         :username,
         :display_name,
         :password_hash,
         :active,
         :auth_methods,
         :auth_match,
         :groups,
         :token_scopes,
         :all_reverse_sites,
         :reverse_site_ids,
         :allowed_networks,
         :test_control_headers,
         :relay_client_address,
         :pipelines_may_act_as,
         :mock_version,
         :spy_version,
         :environment_id
       ]},
    client_key:
      {ClientApiKey,
       [:id, :tenant_id, :client_id, :name, :key_hash, :existing_client_id, :active, :expires_at]},
    removed_key: {RemovedClientApiKey, [:id, :tenant_id, :key_hash, :existing_pair]},
    address: {ProxyIpAddress, [:id, :tenant_id, :client_id, :ip_address, :active]},
    subject: {ClientJwtSubject, [:id, :tenant_id, :client_id, :trusted_issuer_id, :subject]},
    issuer:
      {TrustedIssuer,
       [
         :id,
         :tenant_id,
         :issuer,
         :kind,
         :jwks_url,
         :introspection_url,
         :introspection_auth_profile_id,
         :introspection_cache_s,
         :audiences,
         :subject_claim,
         :scope_claim,
         :groups_claim,
         :accept_unmapped_subjects,
         :active
       ]},
    signing_key:
      {TokenSigningKey,
       [
         :id,
         :tenant_id,
         :kid,
         :algorithm,
         :public_jwk,
         :encrypted_private_key,
         :retired_at,
         :inserted_at
       ]},
    api_key:
      {ApiKey,
       [
         :id,
         :tenant_id,
         :default_tenant_id,
         :user_id,
         :conversation_id,
         :api_key_hash,
         :name,
         :role,
         :view_unmasked,
         :disabled,
         :expires_at
       ]},
    user:
      {User,
       [
         :id,
         :name,
         :email,
         :is_super_admin,
         :disabled,
         :must_change_password,
         :current_tenant_id,
         # For signing in to Alternera itself, and for its pages.
         :hashed_password,
         :setup_pending,
         :made_for_guest,
         :inserted_at,
         :timezone,
         :auto_pause_on_expand,
         :pause_on_focus_lost,
         :default_editor_layout
       ]},
    membership:
      {UserTenantMembership,
       [:id, :user_id, :tenant_id, :role, :disabled, :view_unmasked, :assistant_allowed]}
  }

  @doc "The schema the rows of `kind` are structs of."
  @spec schema(atom()) :: module()
  def schema(kind), do: @fields |> Map.fetch!(kind) |> elem(0)

  @doc """
  The objects of `scope` as the database has them now. Raises when it cannot
  be read.
  """
  @spec read(scope()) :: [object()]
  def read(scope) do
    scope
    |> queries()
    |> Enum.flat_map(fn {kind, query} ->
      query |> Repo.all(timeout: @read_timeout_ms) |> Enum.flat_map(&objects(kind, &1))
    end)
  end

  defp queries(:all) do
    for(kind <- Map.keys(@fields), do: {kind, select_of(kind)}) ++
      [
        site: sites(),
        environment: environments(),
        auth_profile: auth_profiles(),
        session: sessions()
      ]
  end

  # The pairs removed from the tenant come with a client's change: taking a
  # client ID and secret away moves its hash there. So does the tenant, which
  # may be newer than the last full read.
  defp queries({:client, id}) do
    [
      client: where(select_of(:client), [r], r.id == ^id),
      tenant:
        from(r in select_of(:tenant),
          join: c in Client,
          on: c.tenant_id == r.id,
          where: c.id == ^id
        ),
      client_key: where(select_of(:client_key), [r], r.client_id == ^id),
      address: where(select_of(:address), [r], r.client_id == ^id),
      subject: where(select_of(:subject), [r], r.client_id == ^id),
      removed_key:
        from(r in select_of(:removed_key),
          join: c in Client,
          on: c.tenant_id == r.tenant_id,
          where: c.id == ^id
        )
    ]
  end

  defp queries({:tenant, id}), do: [tenant: where(select_of(:tenant), [r], r.id == ^id)]

  # Its rows went with it.
  defp queries({:deleted_tenant, id}), do: queries({:tenant, id})

  defp queries({:issuer, id}) do
    [
      issuer: where(select_of(:issuer), [r], r.id == ^id),
      auth_profile: where(auth_profiles(), [_p, i], i.id == ^id),
      subject: where(select_of(:subject), [r], r.trusted_issuer_id == ^id)
    ]
  end

  defp queries({:user, id}) do
    [
      user: where(select_of(:user), [r], r.id == ^id),
      membership: where(select_of(:membership), [r], r.user_id == ^id),
      api_key: where(select_of(:api_key), [r], r.user_id == ^id)
    ] ++ queries({:sessions, id})
  end

  defp queries({:sessions, user_id}),
    do: [session: where(sessions(), [r], r.subject == ^subject(user_id))]

  defp queries({:signing_keys, tenant_id}),
    do: [signing_key: where(select_of(:signing_key), [r], r.tenant_id == ^tenant_id)]

  defp queries({:site, id}), do: [site: where(sites(), [r], r.id == type(^id, Ecto.UUID))]

  defp queries({:environment, id}),
    do: [environment: where(environments(), [r], r.id == type(^id, Ecto.UUID))]

  defp queries({:auth_profile, id}),
    do: [auth_profile: where(auth_profiles(), [p], p.id == type(^id, Ecto.UUID))]

  defp select_of(kind) do
    {schema, fields} = Map.fetch!(@fields, kind)
    from(r in schema, select: map(r, ^fields))
  end

  # The sessions that are good: an ended one's row has another purpose, and a
  # token made for one thing only (a password reset) names it as its `act`.
  defp sessions do
    from r in Token,
      where: r.purpose == "user" and r.expires_at > ^DateTime.utc_now(),
      where: is_nil(r.extra_data) or is_nil(fragment("?->>'act'", r.extra_data)),
      select: %{id: r.jti, subject: r.subject, expires_at: r.expires_at}
  end

  @doc "How a token names the user `user_id`."
  @spec subject(String.t()) :: String.t()
  def subject(user_id), do: "user?id=" <> user_id

  # By their tables: the schemas belong to parts that stand above this one.
  defp sites do
    from r in "reverse_sites",
      select: %{
        id: type(r.id, Ecto.UUID),
        environment_id: type(r.environment_id, Ecto.UUID)
      }
  end

  # What a trusted issuer that is asked about each token is asked with, its
  # secret encrypted as it is stored.
  defp auth_profiles do
    from p in "auth_profiles",
      join: i in TrustedIssuer,
      on: i.introspection_auth_profile_id == p.id,
      distinct: p.id,
      select: %{
        id: type(p.id, Ecto.UUID),
        tenant_id: type(p.tenant_id, Ecto.UUID),
        name: p.name,
        client_id: p.client_id,
        encrypted_client_secret: p.encrypted_client_secret
      }
  end

  defp environments do
    from r in "environments",
      select: %{
        id: type(r.id, Ecto.UUID),
        tenant_id: type(r.tenant_id, Ecto.UUID),
        settings: r.settings,
        source: r.source,
        builtin: r.builtin
      }
  end

  @doc "The ETS objects of one row: the row, and what it is found by."
  @spec objects(atom(), map()) :: [object()]
  def objects(kind, row), do: [{{kind, row.id}, row} | found_by(kind, row)]

  defp found_by(:client, %{username: username} = row) when is_binary(username),
    do: [{{:by, :username, username}, row.id}]

  # The address is compared without regard to case, as the column is.
  defp found_by(:user, row),
    do: [{{:by, :email, row.email |> to_string() |> HeaderUtils.lower_value()}, row.id}]

  defp found_by(:client_key, row), do: [{{:by, :key_hash, row.key_hash}, row.id}]
  defp found_by(:address, row), do: [{{:by, :address, row.ip_address}, row.id}]

  defp found_by(:subject, row),
    do: [{{:by, :subject, {row.trusted_issuer_id, row.subject}}, row.id}]

  defp found_by(_kind, _row), do: []

  @doc """
  The match patterns of the rows `scope` covers in the copy, for what a fresh
  read no longer holds. Removed pairs stay: they are only ever added.
  """
  @spec held({atom(), String.t()}) :: [tuple()]
  def held({:client, id}) do
    [{{:client, id}, :_}] ++
      for kind <- [:client_key, :address, :subject], do: {{kind, :_}, %{client_id: id}}
  end

  def held({:deleted_tenant, id}), do: [{{:tenant, id}, :_}, {{:_, :_}, %{tenant_id: id}}]

  def held({:issuer, id}),
    do: [{{:issuer, id}, :_}, {{:subject, :_}, %{trusted_issuer_id: id}}]

  def held({:user, id}) do
    [{{:user, id}, :_} | held({:sessions, id})] ++
      for kind <- [:membership, :api_key], do: {{kind, :_}, %{user_id: id}}
  end

  def held({:sessions, user_id}), do: [{{:session, :_}, %{subject: subject(user_id)}}]

  def held({:signing_keys, tenant_id}), do: [{{:signing_key, :_}, %{tenant_id: tenant_id}}]
  def held({kind, id}), do: [{{kind, id}, :_}]
end
