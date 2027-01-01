defmodule Alternera.Proxy.SignInCopy do
  @moduledoc """
  A full copy in memory of what signing in needs, which answers while the
  database is away: clients with their passwords, keys, addresses and token
  subjects, trusted issuers, tenants' signing keys, the environments requests
  run in, and the API keys of the API and MCP with their users. It is held
  while the installation's Database offline mode is on
  (`Alternera.DatabaseOfflineMode`), and empty otherwise.

  The sign-in caches (`Authenticator`, `TtlCache`) hold what was used in the
  last minutes. A client that has not called for an hour is in none of them,
  so the copy is of every row (`SignInCopy.Rows`), and only of what is
  needed: credentials as hashes, as the database has them.

  ## When it answers

  `read/2` takes both ways to answer. While the database answers it is asked,
  and nothing differs from an installation without the mode. From the first
  health check it misses (`DatabaseHealth.readable?/0`) the copy answers at
  once, without a wait for a connection. A read that is under way then is left,
  and so is one that takes over two seconds: a connection to a server that has
  just gone is waited for much longer than that. A read that fails falls back
  to the copy too.

  An end date, a client turned off and a disabled tenant count as they do in
  the database. There is no limit to how long the copy answers.

  ## How it is kept

  `SignInCopy.Loader` reads it when the mode is turned on and every minute
  after, and again what a change touched as soon as it is saved
  (`changed/1`), which every other node is sent as well. A node that has lost
  the database while the others have it so still learns that a client was
  turned off. A node that has lost both keeps what it had.
  """

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.Client
  alias Alternera.Accounts.User
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Waiting
  alias Alternera.Proxy.SignInCopy.Loader
  alias Alternera.Proxy.SignInCopy.Rows

  @table :proxy_sign_in_copy
  @loaded {__MODULE__, :loaded}
  @wait_ms 2_000

  @doc "Creates the table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

    :ok
  rescue
    # Two callers racing to create the table: the loser finds it made.
    ArgumentError -> :ok
  end

  @doc "Whether the copy holds anything to answer from."
  @spec loaded?() :: boolean()
  def loaded?, do: :persistent_term.get(@loaded, false)

  @doc "Whether an answer comes from the copy now, and not from the database."
  @spec answers?() :: boolean()
  def answers?, do: not DatabaseHealth.readable?() and loaded?()

  @doc """
  `from_database.()`, or `from_copy.()` while the database is away
  (`answers?/0`). With a copy loaded, a read of the database that raises or
  answers `{:error, _}`, or takes longer than two seconds, is logged and
  answered from the copy; without one it raises or answers as it is.
  """
  @spec read((-> result), (-> result)) :: result when result: term()
  def read(from_database, from_copy) do
    cond do
      not loaded?() -> from_database.()
      not DatabaseHealth.readable?() -> from_copy.()
      true -> ask(from_database, from_copy)
    end
  end

  defp ask(from_database, from_copy) do
    case Waiting.ask(from_database, &(&1 >= @wait_ms or not DatabaseHealth.readable?())) do
      {:answer, {:error, error}} -> fall_back(inspect(error, limit: 20), from_copy)
      {:answer, answer} -> answer
      {:failed, reason} -> fall_back(reason, from_copy)
    end
  end

  defp fall_back(reason, from_copy) do
    Logger.error("[SignInCopy] the database did not answer, the copy does: #{reason}")
    from_copy.()
  end

  @doc """
  What `scope` names has changed in the database: the copy is brought up to
  date, here and on every other node. Returns at once, and does nothing with
  the mode off.
  """
  @spec changed(Rows.scope()) :: :ok
  defdelegate changed(scope), to: Loader

  # -- the rows ----------------------------------------------------------------

  @doc "The tenant `id`, with the fields the copy holds, or nil."
  @spec tenant(String.t()) :: struct() | nil
  def tenant(id), do: row(:tenant, id)

  @doc "The client `id` with its `tenant`, or nil."
  @spec client(String.t() | nil) :: Client.t() | nil
  def client(nil), do: nil
  def client(id), do: with_tenant(row(:client, id))

  @doc "The client with this username, with its `tenant`, or nil."
  @spec client_by_username(String.t()) :: Client.t() | nil
  def client_by_username(username), do: client(found(:username, username))

  @doc "A client when it is active and its tenant enabled, else nil."
  @spec active(Client.t() | nil) :: Client.t() | nil
  def active(%{active: true, tenant: %{disabled: false}} = client), do: client
  def active(_client), do: nil

  @doc "The clients' keys with one of these hashes, each with its `client`."
  @spec client_keys([String.t()]) :: [struct()]
  def client_keys(hashes) do
    for hash <- hashes, key = client_key(found(:key_hash, hash)), do: key
  end

  @doc "The client's key with this id, with its `client`, or nil."
  @spec client_key(String.t() | nil) :: struct() | nil
  def client_key(nil), do: nil
  def client_key(id), do: with_client(row(:client_key, id))

  @doc "The hashes of a tenant's client ID and secret pairs, those removed included."
  @spec pair_hashes(String.t()) :: MapSet.t(String.t())
  def pair_hashes(tenant_id) do
    kept =
      select([
        {{{:client_key, :_}, %{tenant_id: tenant_id, existing_client_id: :"$1", key_hash: :"$2"}},
         [{:"=/=", :"$1", nil}], [:"$2"]}
      ])

    removed =
      select([
        {{{:removed_key, :_}, %{tenant_id: tenant_id, existing_pair: true, key_hash: :"$1"}}, [],
         [:"$1"]}
      ])

    MapSet.new(kept ++ removed)
  end

  @doc "Every active address of an active client that signs in by address: all, one client's or one tenant's."
  @spec addresses(:all | {:client | :tenant, String.t()}) :: [map()]
  def addresses(scope) do
    pattern =
      case scope do
        :all -> %{active: true}
        {:client, id} -> %{active: true, client_id: id}
        {:tenant, id} -> %{active: true, tenant_id: id}
      end

    [{{{:address, :_}, pattern}, [], [{:element, 2, :"$_"}]}]
    |> select()
    |> Enum.flat_map(&address_of/1)
  end

  @doc "The address `ip` as `addresses/1` gives it, in a list; none when it signs nobody in."
  @spec address(String.t()) :: [map()]
  def address(ip) do
    case row(:address, found(:address, ip)) do
      %{active: true} = address -> address_of(address)
      _none -> []
    end
  end

  defp address_of(address) do
    client = active(client(address.client_id))

    if client && :ip in client.auth_methods do
      [
        %{
          ip_address: address.ip_address,
          client_id: client.id,
          client_display_name: client.display_name,
          client_auth_methods: client.auth_methods,
          client_auth_match: client.auth_match,
          tenant_id: address.tenant_id,
          mock_version: client.mock_version,
          spy_version: client.spy_version
        }
      ]
    else
      []
    end
  end

  @doc "The trusted issuer `id`, or nil."
  @spec issuer(String.t()) :: struct() | nil
  def issuer(id), do: row(:issuer, id)

  @doc "What maps `subject` of an issuer to a client, with the `client`, in a list."
  @spec subjects(String.t(), String.t()) :: [struct()]
  def subjects(issuer_id, subject) do
    case with_client(row(:subject, found(:subject, {issuer_id, subject}))) do
      nil -> []
      mapping -> [mapping]
    end
  end

  @doc "A tenant's keys for signing tokens, the newest first."
  @spec signing_keys(String.t()) :: [struct()]
  def signing_keys(tenant_id) do
    [{{{:signing_key, :_}, %{tenant_id: tenant_id}}, [], [{:element, 2, :"$_"}]}]
    |> select()
    |> Enum.map(&struct(Rows.schema(:signing_key), &1))
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
  end

  @doc "The environment `id`: its `settings`, `source` and `builtin`, or nil."
  @spec environment(String.t() | nil) :: map() | nil
  def environment(nil), do: nil
  def environment(id), do: raw(:environment, id)

  @doc "The id of the environment that a client or a reverse site names, or nil."
  @spec environment_id(:clients | :reverse_sites, String.t()) :: String.t() | nil
  def environment_id(:clients, id), do: field(raw(:client, id), :environment_id)
  def environment_id(:reverse_sites, id), do: field(raw(:site, id), :environment_id)

  defp field(nil, _name), do: nil
  defp field(row, name), do: Map.fetch!(row, name)

  @doc """
  The auth profile `id` of a tenant, when a trusted issuer is asked about
  tokens with it, or nil: its `name`, `client_id` and
  `encrypted_client_secret`.
  """
  @spec auth_profile(String.t(), String.t()) :: map() | nil
  def auth_profile(tenant_id, id) do
    case raw(:auth_profile, id) do
      %{tenant_id: ^tenant_id} = profile -> profile
      _none -> nil
    end
  end

  # -- the API's keys ----------------------------------------------------------

  @doc """
  The user an API key signs in for the API and MCP, as the API key strategy
  answers it: the key in the user's metadata, and with it the user's enabled
  memberships, which every check of a role then answers from
  (`Accounts.EffectiveRole`). `:error` for a key that does not sign in: an
  unknown one, one turned off or past its end, one of a disabled user or
  tenant, or of a user who is only a guest.
  """
  @spec api_user(String.t()) :: {:ok, User.t()} | :error
  def api_user(api_key) do
    with {:ok, id, hash} <- ApiKey.parse(api_key),
         %{} = key <- row(:api_key, id),
         true <- Plug.Crypto.secure_compare(hash, key.api_key_hash),
         true <- usable?(key),
         %{disabled: disabled} = user when disabled != true <- row(:user, key.user_id),
         {:ok, memberships} <- memberships(user.id) do
      {:ok,
       Ash.Resource.set_metadata(user, %{
         api_key: key,
         using_api_key?: true,
         memberships: memberships
       })}
    else
      _refused -> :error
    end
  end

  defp usable?(key) do
    not key.disabled and DateTime.after?(key.expires_at, DateTime.utc_now()) and
      (key.tenant_id == nil or match?(%{disabled: false}, tenant(key.tenant_id)))
  end

  defp memberships(user_id) do
    all =
      [{{{:membership, :_}, %{user_id: user_id}}, [], [{:element, 2, :"$_"}]}]
      |> select()
      |> Enum.map(&struct(Rows.schema(:membership), &1))

    {guest, member} = Enum.split_with(all, &(&1.role == :guest))

    if guest != [] and member == [],
      do: :error,
      else: {:ok, Enum.reject(member, & &1.disabled)}
  end

  # -- the table ---------------------------------------------------------------

  @doc """
  Puts `objects` in place of what the copy holds of `scope`. Rows that stay
  are replaced before those that are gone are removed, so a reader never
  finds a row missing that both have.
  """
  @spec put(Rows.scope(), [Rows.object()]) :: :ok
  def put(scope, objects) do
    before = held(scope)
    :ets.insert(@table, objects ++ removed_pairs(scope, before, objects))
    now = MapSet.new(objects, &elem(&1, 0))

    for {key, _value} = object <- before, not MapSet.member?(now, key) do
      # An entry a row is found by may be another row's by now.
      :ets.delete_object(@table, object)
    end

    if scope == :all, do: :persistent_term.put(@loaded, true)
    :ok
  end

  # A client's ID and secret pair that is gone with its client, or that could
  # not be read, stays known as one removed (`pair_hashes/1`): a site whose
  # upstream checks such pairs would else pass it on as one only the upstream
  # knows. A full read has the removed ones from the database.
  defp removed_pairs({:client, _id}, before, objects) do
    still = for {{:client_key, _id}, %{key_hash: hash}} <- objects, into: MapSet.new(), do: hash

    for {{:client_key, id}, %{existing_client_id: pair, key_hash: hash} = key} <- before,
        pair != nil and not MapSet.member?(still, hash) do
      removed = %{id: id, tenant_id: key.tenant_id, key_hash: hash, existing_pair: true}
      {{:removed_key, id}, removed}
    end
  end

  defp removed_pairs(_scope, _before, _objects), do: []

  defp held(:all), do: :ets.tab2list(@table)

  defp held(scope) do
    for pattern <- Rows.held(scope),
        {{kind, _id}, row} <- :ets.match_object(@table, pattern),
        object <- Rows.objects(kind, row),
        do: object
  end

  @doc "Empties the copy: the mode is off."
  @spec clear() :: :ok
  def clear do
    :persistent_term.put(@loaded, false)
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc "The enabled tenants, each with its environments (`{id, source}`)."
  @spec tenants() :: [{String.t(), [{String.t(), String.t()}]}]
  def tenants do
    environments =
      [{{{:environment, :_}, :"$1"}, [], [:"$1"]}]
      |> select()
      |> Enum.group_by(& &1.tenant_id, &{&1.id, &1.source})

    for id <- select([{{{:tenant, :"$1"}, %{disabled: false}}, [], [:"$1"]}]),
        do: {id, Map.get(environments, id, [])}
  end

  @doc "How many clients the copy holds."
  @spec clients() :: non_neg_integer()
  def clients, do: :ets.select_count(@table, [{{{:client, :_}, :_}, [], [true]}])

  defp with_tenant(nil), do: nil

  defp with_tenant(client) do
    case tenant(client.tenant_id) do
      nil -> nil
      tenant -> %{client | tenant: tenant}
    end
  end

  defp with_client(nil), do: nil

  defp with_client(row) do
    case client(row.client_id) do
      nil -> nil
      client -> %{row | client: client}
    end
  end

  defp row(_kind, nil), do: nil

  defp row(kind, id) do
    case raw(kind, id) do
      nil -> nil
      row -> struct(Rows.schema(kind), row)
    end
  end

  defp raw(kind, id), do: value({kind, id})
  defp found(index, value), do: value({:by, index, value})

  defp value(key) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> value
      [] -> nil
    end
  end

  defp select(spec), do: :ets.select(@table, spec)
end
