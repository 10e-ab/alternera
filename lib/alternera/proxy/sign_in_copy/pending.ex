defmodule Alternera.Proxy.SignInCopy.Pending do
  @moduledoc """
  What was decided about sign-ins while the database was away, and is not in
  it yet: sessions begun (`:session`), sessions ended (`:signed_out`) and access
  taken away (`:taken`, `SignInCopy.TakenAccess`).

  Every node holds all of it. An entry is sent to the others as it is made,
  and again in full to a node that joins, encrypted with the installation's
  key. Each node also keeps its entries in an encrypted file in the spool's
  directory, so that a restart loses none.

  When the database can be read and written again each node that holds entries
  writes them, in the order they were made, and tells the others. Writing one
  twice changes nothing. Until all are written `SignInCopy` goes on answering
  (`any?/0`): the database would not know a session begun during the outage,
  and would take one that was ended for a good one.
  """

  use GenServer

  require Logger

  import Ecto.Query

  alias Alternera.Accounts.Token
  alias Alternera.Accounts.User
  alias Alternera.InstanceIdentity
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.TakenAccess
  alias Alternera.Repo
  alias AshAuthentication.TokenResource

  @topic "proxy:sign_in_pending"
  @table :proxy_sign_in_pending
  @used :proxy_sign_in_used
  @look_ms 1_000

  @typedoc """
  A session's has its `jti`, `user_id` and `expires_at`, and one that was begun
  the `password` it was begun with (`password_mark/1`). Access taken away has
  `of` (the kind of row and its id), `owner` (the user or client that is told),
  and `by_id` and `by`, who took it.
  """
  @type entry :: %{
          required(:id) => String.t(),
          required(:kind) => :session | :signed_out | :taken,
          required(:at) => DateTime.t(),
          optional(atom()) => term()
        }

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Creates the tables if they do not exist."
  @spec init_cache() :: :ok
  def init_cache do
    for table <- [@table, @used], :ets.whereis(table) == :undefined do
      :ets.new(table, [:set, :public, :named_table, read_concurrency: true])
    end

    :ok
  rescue
    # Two callers racing to create a table: the loser finds it made.
    ArgumentError -> :ok
  end

  @doc "Whether anything waits to be written."
  @spec any?() :: boolean()
  def any?, do: :ets.info(@table, :size) not in [0, :undefined]

  @doc "The entries, the oldest first."
  @spec all() :: [entry()]
  def all do
    @table
    |> :ets.tab2list()
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort_by(&{DateTime.to_unix(&1.at, :microsecond), &1.id})
  end

  @doc """
  Whether the session with this token id was begun, with which password
  (`password_mark/1`), or ended here, or nil when nothing is known of it.
  """
  @spec session(String.t()) :: {:begun, String.t()} | :ended | nil
  def session(jti) do
    if :ets.member(@table, {:signed_out, jti}) do
      :ended
    else
      case :ets.lookup(@table, {:session, jti}) do
        [{_key, entry}] -> {:begun, entry.password}
        [] -> nil
      end
    end
  end

  @doc """
  Says which password a hash is of, without being one. A change of password
  ends every session, and the database cannot end one it does not know.
  """
  @spec password_mark(String.t() | nil) :: String.t() | nil
  def password_mark(nil), do: nil
  def password_mark(hash), do: :sha256 |> :crypto.hash(hash) |> Base.encode16()

  @doc "The entry that took access from this row, or nil."
  @spec taken(TakenAccess.kind(), String.t()) :: entry() | nil
  def taken(kind, id) do
    case :ets.lookup(@table, {:taken, {kind, id}}) do
      [{_key, entry}] -> entry
      [] -> nil
    end
  rescue
    # No table: nothing was decided on this node.
    ArgumentError -> nil
  end

  @doc """
  Keeps a session begun or ended, or access taken away, here and on every other node. Answers when
  it is in this node's file; a file that cannot be written is logged, and the
  entry counts all the same.
  """
  @spec add(:session | :signed_out | :taken, map()) :: :ok
  def add(:session, %{jti: _, user_id: _, expires_at: _, password: _} = session),
    do: keep(:session, session)

  def add(:signed_out, %{jti: _, user_id: _, expires_at: _} = session),
    do: keep(:signed_out, session)

  def add(:taken, %{of: {_kind, _id}, owner: _, by_id: _, by: _} = taken), do: keep(:taken, taken)

  defp keep(kind, details) do
    entry = Map.merge(details, %{id: Ash.UUID.generate(), kind: kind, at: DateTime.utc_now()})
    GenServer.call(__MODULE__, {:add, entry})
  end

  @doc """
  Takes the one use of a code that is good for `ttl_ms`: true the first time.
  The other nodes are told, so a code is used up on all of them, but for the
  moment that takes: two nodes given the same code at once can both take it.
  """
  @spec use_once(String.t(), pos_integer()) :: boolean()
  def use_once(id, ttl_ms) do
    until = System.system_time(:millisecond) + ttl_ms
    first? = :ets.insert_new(@used, {id, until})
    if first?, do: broadcast({:used, node(), id, until})
    first?
  end

  @doc "Writes what waits now, and waits for it (tests)."
  @spec write_now() :: :ok
  def write_now, do: GenServer.call(__MODULE__, :write_now, 30_000)

  @doc "Drops everything that waits, unwritten (tests)."
  @spec forget_all() :: :ok
  def forget_all, do: GenServer.call(__MODULE__, :forget_all)

  # -- server ------------------------------------------------------------------

  @impl true
  def init(opts) do
    init_cache()
    :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
    :ok = :net_kernel.monitor_nodes(true)

    state = %{
      path: opts[:path] || SealedTerm.path(InstanceIdentity.id(), "sign_ins"),
      timer: nil,
      writing: nil
    }

    Enum.each(SealedTerm.read(state.path, "what was decided in the outage") || [], &insert/1)
    # A node that is up may hold entries this one missed while it was away.
    broadcast({:tell_me, node()})
    {:ok, look_later(state)}
  end

  @impl true
  def handle_call({:add, entry}, _from, state) do
    learn(entry)
    save(state.path)
    broadcast({:entries, node(), SealedTerm.seal([entry])})
    {:reply, :ok, look_later(state)}
  end

  def handle_call(:write_now, _from, state) do
    written(write(all()), state)
    {:reply, :ok, state}
  end

  def handle_call(:forget_all, _from, state) do
    :ets.delete_all_objects(@table)
    save(state.path)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:look, state) do
    forget_used()
    state = %{state | timer: nil}

    if any?() and state.writing == nil and writable?() do
      entries = all()
      server = self()
      {_pid, ref} = spawn_monitor(fn -> send(server, {:wrote, write(entries)}) end)
      {:noreply, %{state | writing: ref}}
    else
      {:noreply, look_later(state)}
    end
  end

  def handle_info({:wrote, ids}, state) do
    written(ids, state)
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{writing: ref} = state) do
    if reason != :normal,
      do: Logger.error("[SignInCopy] writing what waited ended: #{inspect(reason)}")

    {:noreply, look_later(%{state | writing: nil})}
  end

  # What this node sent itself.
  def handle_info(message, state) when elem(message, 1) == node(), do: {:noreply, state}

  def handle_info({:entries, origin, sealed}, state) do
    case SealedTerm.unseal(sealed) do
      {:ok, entries} ->
        Enum.each(entries, &learn/1)
        if entries != [], do: save(state.path)
        {:noreply, look_later(state)}

      {:error, reason} ->
        Logger.error(
          "[SignInCopy] could not read what #{origin} decided about sign-ins: " <>
            "#{inspect(reason)}. Do both nodes have the same CLOAK_KEY?"
        )

        {:noreply, state}
    end
  end

  def handle_info({:written, _origin, ids}, state) do
    note(ids)
    remove(ids)
    save(state.path)
    {:noreply, state}
  end

  def handle_info({:used, _origin, id, until}, state) do
    :ets.insert(@used, {id, until})
    {:noreply, state}
  end

  def handle_info({:tell_me, _origin}, state), do: {:noreply, tell(state)}
  def handle_info({:nodeup, _node}, state), do: {:noreply, tell(state)}
  def handle_info({:nodedown, _node}, state), do: {:noreply, state}

  def handle_info(message, state) do
    Logger.warning("[SignInCopy] unexpected message ignored: #{inspect(message, limit: 5)}")
    {:noreply, state}
  end

  defp tell(state) do
    if any?(), do: broadcast({:entries, node(), SealedTerm.seal(all())})
    state
  end

  defp look_later(%{timer: nil, writing: nil} = state),
    do: %{state | timer: Process.send_after(self(), :look, @look_ms)}

  defp look_later(state), do: state

  # Written, and not only read: a standby that answers cannot take them.
  defp writable?, do: DatabaseHealth.readable?() and DatabaseHealth.status().state == :online

  # Access taken twice is as it was the first time, on every node.
  defp learn(entry) do
    case :ets.lookup(@table, key(entry)) do
      [{_key, %{at: at}}] when entry.kind == :taken ->
        if DateTime.before?(entry.at, at), do: insert(entry)

      known ->
        insert(entry)
        if known == [] and entry.kind == :taken, do: TakenAccess.enforce(entry)
    end
  end

  # By what a reader looks for. One session is begun once and ended once.
  defp insert(entry), do: :ets.insert(@table, {key(entry), entry})

  defp key(%{kind: :taken, of: of}), do: {:taken, of}
  defp key(%{kind: kind, jti: jti}), do: {kind, jti}

  defp remove(ids) do
    for entry <- all(), entry.id in ids, do: :ets.delete(@table, key(entry))
    :ok
  end

  defp forget_used do
    now = System.system_time(:millisecond)
    :ets.select_delete(@used, [{{:_, :"$1"}, [{:<, :"$1", now}], [true]}])
  end

  # -- the database ------------------------------------------------------------

  # The ids of those written. It stops at the first that fails, so that they
  # are written in order.
  defp write(entries) do
    entries
    |> Enum.reduce_while([], fn entry, ids ->
      case write_one(entry) do
        :ok ->
          {:cont, [entry.id | ids]}

        {:error, reason} ->
          Logger.error(
            "[SignInCopy] a decision of the outage could not be written, and is tried again: " <>
              inspect(reason)
          )

          {:halt, ids}
      end
    end)
  end

  # The password may have been changed on a node that had the database, which
  # ended every session it knew of.
  defp write_one(%{kind: :session} = entry) do
    user =
      Repo.one(
        from(u in User, where: u.id == ^entry.user_id, select: [:hashed_password, :disabled])
      )

    if user && not user.disabled && password_mark(user.hashed_password) == entry.password,
      do: write_session(entry),
      else: refuse_session(entry)
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp write_one(%{kind: :signed_out} = entry) do
    TokenResource.Actions.revoke_jti(Token, entry.jti, SignInCopy.subject(entry.user_id))
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp write_one(%{kind: :taken} = entry), do: TakenAccess.write(entry)

  defp write_session(entry) do
    now = DateTime.utc_now()

    # A row that is there stays: it may say that the session was ended.
    Repo.insert_all(
      "tokens",
      [
        %{
          jti: entry.jti,
          subject: SignInCopy.subject(entry.user_id),
          purpose: "user",
          expires_at: DateTime.truncate(entry.expires_at, :second),
          created_at: now,
          updated_at: now
        }
      ],
      on_conflict: :nothing
    )

    Repo.update_all(
      from(u in User,
        where: u.id == ^entry.user_id,
        where: is_nil(u.last_signed_in_at) or u.last_signed_in_at < ^entry.at
      ),
      set: [last_signed_in_at: entry.at]
    )

    :ok
  end

  defp refuse_session(entry) do
    Logger.warning(
      "[SignInCopy] a session that user #{entry.user_id} began in the outage is ended: " <>
        "the password was changed, or the user blocked or deleted, since"
    )

    with :ok <-
           TokenResource.Actions.revoke_jti(Token, entry.jti, SignInCopy.subject(entry.user_id)) do
      # The pages it has open.
      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "user_status:#{entry.user_id}",
        :sessions_revoked
      )
    end
  end

  # The copy is to have them before they are gone from here, or a session of
  # the outage would be unknown to both for a moment.
  defp written([], _state), do: :ok

  defp written(ids, state) do
    note(ids)
    for user_id <- users(ids), do: SignInCopy.changed({:sessions, user_id})
    remove(ids)
    save(state.path)
    broadcast({:written, node(), ids})

    Logger.info("[SignInCopy] wrote #{length(ids)} decisions of the outage")
  end

  defp note(ids), do: for(entry <- all(), entry.id in ids, do: SignInCopy.note(entry))

  defp users(ids),
    do: for(entry <- all(), entry.id in ids, entry.kind != :taken, uniq: true, do: entry.user_id)

  # -- the file and the other nodes ----------------------------------------------

  defp save(path) do
    entries = all()
    SealedTerm.save(path, if(entries != [], do: entries), "what was decided in the outage")
  end

  defp broadcast(message) do
    with {:error, reason} <- Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, message) do
      Logger.error("[SignInCopy] could not tell the other nodes: #{inspect(reason)}")
    end
  end
end
