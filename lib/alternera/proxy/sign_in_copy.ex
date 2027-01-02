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

  ## People

  It also holds users' password hashes and their sessions, for signing in to
  Alternera itself (`AlterneraWeb.OfflineSignIn`). What is decided about a
  session while the database is away is kept in `SignInCopy.Pending` until it
  can be written.
  """

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.Client
  alias Alternera.Accounts.User
  alias Alternera.HeaderUtils
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Waiting
  alias Alternera.Proxy.SignInCopy.Loader
  alias Alternera.Proxy.SignInCopy.Pending
  alias Alternera.Proxy.SignInCopy.Rows
  alias Alternera.Proxy.SignInCopy.TakenAccess

  @table :proxy_sign_in_copy
  @loaded {__MODULE__, :loaded}
  @wait_ms 2_000

  # What access can be taken from while the database is away.
  @access_kinds [:user, :api_key, :client, :client_key]

  @doc "Creates the table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

    _made_once = counter()
    :ok
  rescue
    # Two callers racing to create the table: the loser finds it made.
    ArgumentError -> :ok
  end

  @doc "Whether the copy holds anything to answer from."
  @spec loaded?() :: boolean()
  def loaded?, do: :persistent_term.get(@loaded, false)

  @doc """
  Whether an answer comes from the copy now, and not from the database: that is
  away, or does not have yet what was decided while it was (`Pending.any?/0`).
  """
  @spec answers?() :: boolean()
  def answers?, do: loaded?() and (not DatabaseHealth.readable?() or Pending.any?())

  @doc """
  Whether the database cannot be read, and this copy can. A page asks this, not
  `answers?/0`: with a decision that still waits, as after a sign-in to a
  database that cannot save, everything but sign-ins is read as usual.
  """
  @spec away?() :: boolean()
  def away?, do: loaded?() and not DatabaseHealth.readable?()

  @doc """
  Whether what is decided about sign-ins is kept until it can be written
  (`SignInCopy.Pending`): the database is away, or answers and cannot save. A
  sign-in has to write a session.
  """
  @spec keeps_decisions?() :: boolean()
  def keeps_decisions?, do: loaded?() and (answers?() or not DatabaseHealth.up?())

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
      answers?() -> from_copy.()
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
         {:ok, memberships} <- api_memberships(user.id) do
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

  defp api_memberships(user_id) do
    {guest, member} = all_memberships(user_id)

    if guest != [] and member == [],
      do: :error,
      else: {:ok, Enum.reject(member, & &1.disabled)}
  end

  defp all_memberships(user_id) do
    [{{{:membership, :_}, %{user_id: user_id}}, [], [{:element, 2, :"$_"}]}]
    |> select()
    |> Enum.map(&struct(Rows.schema(:membership), &1))
    |> Enum.split_with(&(&1.role == :guest))
  end

  # -- people ------------------------------------------------------------------

  @doc "The user `id`, or nil."
  @spec user(String.t()) :: User.t() | nil
  def user(id), do: row(:user, id)

  @doc "The user with this address, whatever its case, or nil."
  @spec user_by_email(String.t()) :: User.t() | nil
  def user_by_email(email), do: user(found(:email, HeaderUtils.lower_value(email)))

  @doc "The super admin that `admin` signs in as (`Alternera.Admin.super_admin/0`), or nil."
  @spec super_admin() :: User.t() | nil
  def super_admin do
    [{{{:user, :_}, %{is_super_admin: true, disabled: false}}, [], [{:element, 2, :"$_"}]}]
    |> select()
    |> Enum.reject(&Pending.taken(:user, &1.id))
    |> Enum.min_by(&{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}, fn -> nil end)
    |> case do
      nil -> nil
      user -> row(:user, user.id)
    end
  end

  @doc "The addresses of the installation's administrators who are not turned off."
  @spec administrators() :: [String.t()]
  def administrators do
    for user <-
          select([
            {{{:user, :_}, %{is_super_admin: true, disabled: false}}, [], [{:element, 2, :"$_"}]}
          ]),
        Pending.taken(:user, user.id) == nil,
        do: to_string(user.email)
  end

  @doc "A user's enabled memberships in enabled tenants, each with its `tenant`. A guest's are left out."
  @spec memberships(String.t()) :: [struct()]
  def memberships(user_id) do
    {_guest, member} = all_memberships(user_id)

    for %{disabled: false} = membership <- member,
        %{disabled: false} = tenant <- [tenant(membership.tenant_id)],
        do: %{membership | tenant: tenant}
  end

  @doc "Whether the user has memberships, and is a guest in all of them."
  @spec guest_only?(User.t()) :: boolean()
  def guest_only?(%{is_super_admin: true}), do: false
  def guest_only?(%{id: id}), do: match?({[_ | _], []}, all_memberships(id))

  @doc "How a token names the user `user_id`."
  @spec subject(String.t()) :: String.t()
  defdelegate subject(user_id), to: Rows

  @doc "Whether the session of `user_id` with this token id is a good one."
  @spec session?(String.t(), String.t()) :: boolean()
  def session?(jti, user_id) do
    case Pending.session(jti) do
      :ended -> false
      {:begun, password} -> password?(user_id, password)
      nil -> field(raw(:session, jti), :subject) == subject(user_id)
    end
  end

  # Another node may have sent a new password since.
  defp password?(user_id, mark) do
    case user(user_id) do
      %{hashed_password: hash} when is_binary(hash) -> Pending.password_mark(hash) == mark
      _nobody -> false
    end
  end

  @doc "Puts what `Pending` has written in the copy, ahead of the next read."
  @spec note(Pending.entry()) :: :ok
  def note(%{kind: :session} = entry) do
    row = %{id: entry.jti, subject: subject(entry.user_id), expires_at: entry.expires_at}

    if loaded?() and password?(entry.user_id, entry.password) do
      :ets.insert(@table, Rows.objects(:session, row))
      changed()
    end

    :ok
  end

  def note(%{kind: :signed_out} = entry) do
    :ets.delete(@table, {:session, entry.jti})
    changed()
  end

  def note(%{kind: :taken, of: {kind, id}}) do
    if row = value({kind, id}) do
      :ets.insert(@table, {{kind, id}, TakenAccess.turned_off(kind, row)})
      changed()
    end

    :ok
  end

  # -- taking access away --------------------------------------------------------

  @typedoc """
  Something that signs in. `of` is a key's user or client, and `taken` says who
  took its access during this outage.
  """
  @type access :: %{
          kind: TakenAccess.kind(),
          id: String.t(),
          name: String.t(),
          of: String.t() | nil,
          tenants: [String.t()],
          taken: nil | %{by: String.t(), at: DateTime.t()}
        }

  @doc """
  The users, API keys, clients and clients' keys that sign in and whose name,
  address or owner has `text` in it, whatever its case, and those whose access
  was taken during the outage. At most `limit`, by name.
  """
  @spec find_access(String.t(), pos_integer()) :: [access()]
  def find_access(text, limit) do
    text = text |> String.trim() |> HeaderUtils.lower_value()

    if text == "" do
      []
    else
      @access_kinds
      |> Enum.flat_map(&accesses/1)
      |> Enum.filter(&(HeaderUtils.lower_value("#{&1.name} #{&1.of}") =~ text))
      |> Enum.sort_by(&{HeaderUtils.lower_value(&1.name), &1.kind, &1.id})
      |> Enum.take(limit)
    end
  end

  # As they are in the database: one that was off before has nothing to take.
  defp accesses(kind) do
    off = if kind in [:user, :api_key], do: %{disabled: true}, else: %{active: false}

    for row <- select([{{{kind, :_}, :"$1"}, [], [:"$1"]}]),
        not match_off?(row, off),
        access = access(kind, row),
        do: access
  end

  defp match_off?(row, off), do: Enum.all?(off, fn {field, value} -> row[field] == value end)

  defp access(:user, user) do
    tenants = for membership <- memberships(user.id), do: membership.tenant.name
    access(:user, user, user.name || to_string(user.email), to_string(user.email), tenants)
  end

  # The assistant's own, which end with its conversation.
  defp access(:api_key, %{conversation_id: id}) when id != nil, do: nil

  defp access(:api_key, key) do
    owner = raw(:user, key.user_id)
    access(:api_key, key, key.name, owner && to_string(owner.email), tenant_names(key.tenant_id))
  end

  defp access(:client, client) do
    name = client.display_name || client.username
    access(:client, client, name, client.username, tenant_names(client.tenant_id))
  end

  defp access(:client_key, key) do
    client = raw(:client, key.client_id)
    # A node that runs older code during a deploy sends rows without the name.
    name = key[:name] || "Key"
    of = client && (client.display_name || client.username)
    access(:client_key, key, name, of, tenant_names(key.tenant_id))
  end

  defp access(kind, row, name, of, tenants) do
    taken = Pending.taken(kind, row.id)

    %{
      kind: kind,
      id: row.id,
      name: name || "",
      of: of,
      tenants: tenants,
      taken: taken && Map.take(taken, [:by, :at])
    }
  end

  defp tenant_names(nil), do: []
  defp tenant_names(id), do: for(%{name: name} <- [tenant(id)], do: name)

  @doc """
  Takes a user's, a key's or a client's access away on every node, in the name
  of `by`, a super admin who is not that user. For while the database is away:
  with it, the ordinary pages do this. In effect on this node when it answers.
  """
  @spec take_access(TakenAccess.kind(), String.t(), User.t()) :: :ok | {:error, String.t()}
  def take_access(kind, id, by) when kind in @access_kinds and is_binary(id) do
    row = raw(kind, id)

    cond do
      not keeps_decisions?() ->
        {:error, "The database is back: use the ordinary pages."}

      not match?(%{is_super_admin: true, disabled: false}, raw(:user, by.id)) ->
        {:error, "Only an administrator of the installation can do this."}

      kind == :user and id == by.id ->
        {:error, "You cannot block yourself."}

      row == nil ->
        {:error, "It does not exist any more."}

      true ->
        by_name = by.name || to_string(by.email)
        Logger.warning("[SignInCopy] #{by_name} takes access from the #{kind} #{id}")

        Pending.add(:taken, %{
          of: {kind, id},
          name: (access(kind, row) || %{name: id}).name,
          owner: owner(kind, row),
          by_id: by.id,
          by: by_name
        })
    end
  end

  defp owner(:api_key, key), do: key.user_id
  defp owner(:client_key, key), do: key.client_id
  defp owner(_kind, row), do: row.id

  @doc """
  What a client certificate matched, unless its client was turned off during
  the outage, which the store of certificates does not know.
  """
  @spec certificate(result) :: result | {:error, :user_inactive} when result: term()
  def certificate({:ok, %{client_id: client_id}} = matched) do
    if Pending.taken(:client, client_id), do: {:error, :user_inactive}, else: matched
  end

  def certificate(refused), do: refused

  # -- the table ---------------------------------------------------------------

  @doc """
  Puts `objects` in place of what the copy holds of `scope`. Rows that stay
  are replaced before those that are gone are removed, so a reader never
  finds a row missing that both have.
  """
  @spec put(Rows.scope(), [Rows.object()]) :: :ok
  def put(scope, objects) do
    before = held(scope)
    objects = objects ++ removed_pairs(scope, before, objects)
    :ets.insert(@table, objects)
    now = MapSet.new(objects, &elem(&1, 0))

    for {key, _value} = object <- before, not MapSet.member?(now, key) do
      # An entry a row is found by may be another row's by now.
      :ets.delete_object(@table, object)
    end

    if Enum.sort(before) != Enum.sort(objects), do: changed()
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

  @counter {__MODULE__, :counter}

  @doc "A number that is another after every change of the copy."
  @spec version() :: non_neg_integer()
  def version, do: :atomics.get(counter(), 1)

  # After the change is made: whoever reads the number first and the copy then
  # may have a newer copy than the number says, and never an older one.
  defp changed, do: :atomics.add(counter(), 1, 1)

  defp counter do
    with nil <- :persistent_term.get(@counter, nil) do
      counter = :atomics.new(1, signed: false)
      :persistent_term.put(@counter, counter)
      counter
    end
  end

  @doc "All of the copy, as `put(:all, …)` takes it, for this node's next start."
  @spec dump() :: [Rows.object()]
  def dump, do: held(:all)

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

  @doc "The compiled versions of tests that the tenant's clients are set to, each once."
  @spec test_versions(String.t()) :: [{:mock | :spy, pos_integer()}]
  def test_versions(tenant_id) do
    clients = select([{{{:client, :_}, %{tenant_id: tenant_id}}, [], [{:element, 2, :"$_"}]}])

    # 0 is the tests as they are now.
    for client <- clients,
        {type, version} when is_integer(version) and version > 0 <-
          [mock: client.mock_version, spy: client.spy_version],
        uniq: true,
        do: {type, version}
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

  # As the database will have it when what was decided is written.
  defp raw(kind, id) when kind in @access_kinds do
    row = value({kind, id})
    if row && Pending.taken(kind, id), do: TakenAccess.turned_off(kind, row), else: row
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
