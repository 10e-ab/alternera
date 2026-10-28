defmodule AlterneraProxy.Review.Session do
  @moduledoc """
  The shared review of a tenant's failing and stale tests (spec 060): one
  process per tenant and instance, joined by everyone who opens **Review N
  updates** or **Review N failures**, people and agents alike.

  It holds no document and writes no test. A verdict goes straight to the
  rows through `Testing.Review`, which broadcasts `{:review_decided, event}`
  on `"tenant:<id>:tests"`; the session hears that like every Tests page
  does and keeps it in its history for the agents that read it with
  `changes_since/3`. What the session itself owns is who is in the review,
  which item each one is on (`focus`, the claim), the agents' notes, and
  the verdicts agents propose for a person to take.

  Each person keeps their own queue (its scope and order are the page's);
  the session is the layer over the items. An item is
  `"candidate:<id>"` (a pending update candidate), `"failure:<test_id>"`
  or `"pipeline_failure:<pipeline_test_id>"`.

  ## Clients

  As in `Editing.Session`: a page joins as a process client (`lv:` id,
  monitored), an agent as a lease client (`mcp:` id, no process, a lease
  renewed by each call and dropped by the heartbeat once it runs out).
  A client watches (`:watch`) when its role may not write tests.

  Process clients get `{:review, tenant_id, message}`:

    * `{:presence, clients}` — someone joined, left, or moved to an item
    * `{:proposals, proposals}` — a verdict was proposed or withdrawn

  ## Other instances

  Clients are written to `Editing.Client` rows (`kind: :review`,
  `document_id: "tenant"`) on every heartbeat; the session reads the other
  instances' rows into its client list, so who is in the review and on
  which item crosses instances within about thirty seconds. Decisions
  reach another instance only when the nodes are clustered (the PubSub
  topic is local otherwise); the rows' own guards keep an unclustered race
  safe (`Testing.Review`).

  ## The licence

  Without `:collaborative_editing` one person reviews in the session with
  any number of agents: a second person is refused with
  `{:review_cap, names}` and reviews on their own, as before sessions.
  The count is `Editing.Session`'s.
  """

  use GenServer, restart: :transient

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Editing.Access, as: EditingAccess
  alias AlterneraProxy.Editing.Client, as: ClientRow
  alias AlterneraProxy.InstanceIdentity
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.Review

  @document_id "tenant"
  @default_idle_ms 10 * 60_000
  @default_heartbeat_ms 15_000
  @default_lease_ms 5 * 60_000
  @default_rate_per_s 20
  @history_cap 500
  @activity_cap 50
  @call_timeout 15_000

  defmodule Client do
    @moduledoc false
    defstruct [
      :id,
      :pid,
      :ref,
      :actor,
      :name,
      :client_kind,
      :mode,
      :focus,
      :note,
      :assistant_of,
      :lease_until,
      :joined_at,
      calls: []
    ]
  end

  defstruct [
    :tenant_id,
    :idle_timer,
    idle_ms: @default_idle_ms,
    heartbeat_ms: @default_heartbeat_ms,
    lease_ms: @default_lease_ms,
    rate_per_s: @default_rate_per_s,
    clients: %{},
    remote: %{},
    proposals: %{},
    seq: 0,
    history: [],
    activity: []
  ]

  @doc "The `document_id` the review's `Editing.Client` rows carry."
  def document_id, do: @document_id

  @doc false
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Joins the review. A process client passes `pid:`, a lease client
  `lease: true`. Returns `{:ok, client_id, snapshot}`, or `{:error, reason}`
  with `:denied` / `:unknown` (no role in the tenant, or it could not be
  read) or `{:review_cap, names}` (the licence, see the moduledoc).
  """
  def join(session, actor, opts), do: call(session, {:join, opts, actor})

  @doc "Leaves the review."
  def leave(session, client_id), do: call(session, {:leave, client_id})

  @doc """
  Puts a client on `item` (nil for none), with an optional `note` — what an
  agent says it is doing there. The note stays until the next focus.
  """
  def focus(session, client_id, item, note \\ nil),
    do: call(session, {:focus, client_id, item, note})

  @doc """
  Puts a client on the first of `items` that no other client, on this
  instance or another, is on, and returns it as `{:ok, item}`. When every
  one is held it takes the first anyway — someone being on an item is a
  hint, not a lock. `{:ok, nil}` for no items, focus untouched.

  The pick and the focus are one call, so two clients opening the same
  queue at once get different items: picking from a snapshot and focusing
  afterwards let both see the first item free.
  """
  def claim_first(session, client_id, items) when is_list(items),
    do: call(session, {:claim_first, client_id, items})

  @doc """
  Proposes `verdict` (a string, as `Testing.Review` names them) on `item`
  with a `reason`, for a person to take with one click. One proposal per
  item; a newer one replaces it. A decision on the item clears it.
  """
  def propose(session, client_id, item, verdict, reason, args \\ %{}),
    do: call(session, {:propose, client_id, item, verdict, reason, args})

  @doc "Withdraws the proposal on `item` (a person declined it)."
  def drop_proposal(session, client_id, item),
    do: call(session, {:drop_proposal, client_id, item})

  @doc """
  What happened since `seq`: decisions and proposals, the clients and the
  open proposals. `truncated: true` when the history no longer reaches
  back that far.
  """
  def changes_since(session, client_id, seq), do: call(session, {:changes_since, client_id, seq})

  @doc "Whether `client_id` was joined by the same user and key as `actor`."
  def held_by?(session, client_id, actor), do: call(session, {:held_by?, client_id, actor})

  @doc "Clients, proposals, recent activity and the history's last `seq`."
  def snapshot(session), do: call(session, :snapshot)

  defp call(session, message), do: GenServer.call(session, message, @call_timeout)

  @doc """
  Whether `item` names a review item: `candidate:<uuid>`, `failure:<uuid>`
  or `pipeline_failure:<uuid>` (a failing pipeline test, spec 067).
  """
  def item?(item) when is_binary(item) do
    case String.split(item, ":", parts: 2) do
      [type, id] when type in ["candidate", "failure", "pipeline_failure"] ->
        match?({:ok, _}, Ecto.UUID.cast(id))

      _ ->
        false
    end
  end

  def item?(_item), do: false

  # ── lifecycle ───────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    Process.put(:"$callers", Keyword.get(opts, :callers, []))
    Enum.each(Keyword.get(opts, :pdict, []), fn {k, v} -> Process.put(k, v) end)

    setting = fn name, env, default ->
      Keyword.get_lazy(opts, name, fn -> Application.get_env(:alternera_proxy, env, default) end)
    end

    state = %__MODULE__{
      tenant_id: tenant_id,
      idle_ms: setting.(:idle_ms, :review_idle_ms, @default_idle_ms),
      heartbeat_ms: setting.(:heartbeat_ms, :editing_heartbeat_ms, @default_heartbeat_ms),
      lease_ms: setting.(:lease_ms, :editing_lease_ms, @default_lease_ms),
      rate_per_s: setting.(:rate_per_s, :editing_rate_per_s, @default_rate_per_s)
    }

    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "tenant:#{tenant_id}:tests")
    Process.send_after(self(), :heartbeat, state.heartbeat_ms)
    {:ok, schedule_idle(state)}
  end

  @impl true
  def handle_call({:join, opts, actor}, _from, state) do
    agent? = ApiKey.from_actor(actor) != nil

    case join_access(state, actor, agent?) do
      {:granted, mode} ->
        client = new_client(state, opts, actor, mode, agent?)
        state = cancel_idle(%{state | clients: Map.put(state.clients, client.id, client)})
        upsert_row(state, client)
        broadcast(state, {:presence, client_list(state)})
        {:reply, {:ok, client.id, snapshot_of(state)}, state}

      refused ->
        Logger.warning(
          "Review session of tenant #{state.tenant_id}: join refused for " <>
            "#{inspect(actor_id(actor))} (#{inspect(refused)})"
        )

        {:reply, {:error, refused}, state}
    end
  end

  def handle_call({:leave, client_id}, _from, state) do
    {:reply, :ok, state |> drop_client(client_id) |> schedule_idle()}
  end

  def handle_call({:focus, client_id, item, note}, _from, state) do
    with :ok <- valid_item(item, allow_nil: true),
         {:ok, state} <- leased(state, client_id) do
      {:reply, :ok, put_focus(state, client_id, item, note)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:claim_first, client_id, items}, _from, state) do
    with :ok <- valid_items(items),
         {:ok, state} <- leased(state, client_id) do
      held =
        state
        |> client_list()
        |> Enum.reject(&(&1.id == client_id))
        |> MapSet.new(& &1.focus)

      case Enum.find(items, List.first(items), &(not MapSet.member?(held, &1))) do
        nil -> {:reply, {:ok, nil}, state}
        item -> {:reply, {:ok, item}, put_focus(state, client_id, item, nil)}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:propose, client_id, item, verdict, reason, args}, _from, state) do
    with :ok <- valid_item(item),
         {:ok, state} <- leased(state, client_id) do
      client = state.clients[client_id]

      proposal = %{
        item: item,
        verdict: verdict,
        reason: reason,
        args: args || %{},
        by: client.name,
        client_id: client_id,
        at: DateTime.utc_now()
      }

      state =
        %{state | proposals: Map.put(state.proposals, item, proposal)}
        |> remember(%{type: "proposed", item: item, verdict: verdict, by: client.name})

      broadcast(state, {:proposals, state.proposals})
      {:reply, {:ok, proposal}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:drop_proposal, client_id, item}, _from, state) do
    case leased(state, client_id) do
      {:ok, state} -> {:reply, :ok, decline(state, client_id, item)}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:changes_since, client_id, seq}, _from, state) do
    case leased(state, client_id) do
      {:ok, state} -> {:reply, {:ok, changes(state, seq)}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:held_by?, client_id, actor}, _from, state) do
    held? =
      case state.clients do
        %{^client_id => %Client{actor: joined}} ->
          identity(actor) != :nobody and identity(joined) == identity(actor)

        _ ->
          false
      end

    {:reply, held?, state}
  end

  def handle_call(:snapshot, _from, state), do: {:reply, snapshot_of(state), state}

  @impl true
  def handle_info({:review_decided, event}, state) do
    item = Map.get(event, :item)

    entry = %{
      type: "decided",
      item: item,
      test_id: Map.get(event, :test_id),
      verdict: Map.get(event, :verdict),
      by: Map.get(event, :by)
    }

    state = remember(state, entry)
    state = %{state | activity: Enum.take([entry | state.activity], @activity_cap)}

    # A candidate that is settled has nothing left to propose; a failure
    # stays open until the test passes, so its proposal stays until taken.
    if settled?(event) and Map.has_key?(state.proposals, item) do
      state = %{state | proposals: Map.delete(state.proposals, item)}
      broadcast(state, {:proposals, state.proposals})
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.clients, fn {_id, client} -> client.ref == ref end) do
      {client_id, _client} -> {:noreply, state |> drop_client(client_id) |> schedule_idle()}
      nil -> {:noreply, state}
    end
  end

  def handle_info(:heartbeat, state) do
    Process.send_after(self(), :heartbeat, state.heartbeat_ms)
    {:noreply, state |> beat() |> schedule_idle()}
  end

  def handle_info(:idle_stop, state) do
    if state.clients == %{}, do: {:stop, :normal, state}, else: {:noreply, state}
  end

  # The tenant's tests topic carries the list's own messages too.
  def handle_info(_message, state), do: {:noreply, state}

  # ── clients ─────────────────────────────────────────────────────────────

  # Reviewing needs the role that writes tests, watching any role; only a
  # reviewing person counts against the licence.
  defp join_access(state, actor, agent?) do
    case EditingAccess.edit(:test, actor, state.tenant_id) do
      :granted when agent? ->
        {:granted, :edit}

      :granted ->
        with :granted <- review_cap(state, actor), do: {:granted, :edit}

      _ ->
        case EditingAccess.watch(actor, state.tenant_id) do
          :granted -> {:granted, :watch}
          other -> other
        end
    end
  end

  defp new_client(state, opts, actor, mode, agent?) do
    client =
      if Keyword.get(opts, :lease, false) do
        %Client{id: "mcp:" <> Ecto.UUID.generate(), lease_until: now_ms() + state.lease_ms}
      else
        pid = Keyword.fetch!(opts, :pid)
        %Client{id: "lv:" <> Ecto.UUID.generate(), pid: pid, ref: Process.monitor(pid)}
      end

    %{
      client
      | actor: actor,
        name: Review.actor_name(actor),
        client_kind: if(agent?, do: :agent, else: :user),
        assistant_of: assistant_of(actor),
        mode: mode,
        joined_at: DateTime.utc_now()
    }
  end

  defp decline(state, client_id, item) do
    case Map.pop(state.proposals, item) do
      {nil, _} ->
        state

      {proposal, proposals} ->
        state =
          remember(%{state | proposals: proposals}, %{
            type: "declined",
            item: item,
            verdict: proposal.verdict,
            by: state.clients[client_id].name
          })

        broadcast(state, {:proposals, state.proposals})
        state
    end
  end

  defp changes(state, seq) do
    floor = state.seq - length(state.history)
    events = for {s, event} <- Enum.reverse(state.history), s > seq, do: Map.put(event, :seq, s)

    %{
      seq: state.seq,
      events: events,
      truncated: is_integer(seq) and seq < floor,
      clients: client_list(state),
      proposals: Map.values(state.proposals)
    }
  end

  defp drop_client(state, client_id) do
    case Map.pop(state.clients, client_id) do
      {nil, _clients} ->
        state

      {client, clients} ->
        if client.ref, do: Process.demonitor(client.ref, [:flush])
        delete_row(state, client_id)
        state = %{state | clients: clients}
        broadcast(state, {:presence, client_list(state)})
        state
    end
  end

  # A lease client's call renews its lease and counts against its rate;
  # a process client's passes untouched. An unknown client is refused.
  defp leased(state, client_id) do
    case state.clients do
      %{^client_id => %Client{lease_until: until} = client} when is_integer(until) ->
        now = now_ms()
        calls = Enum.filter(client.calls, &(now - &1 < 1_000))

        if length(calls) >= state.rate_per_s do
          Logger.warning(
            "Review session of tenant #{state.tenant_id}: #{client_id} refused: " <>
              "more than #{state.rate_per_s} calls a second"
          )

          {:error, :rate_limited}
        else
          client = %{client | calls: [now | calls], lease_until: now + state.lease_ms}
          {:ok, put_in(state.clients[client_id], client)}
        end

      %{^client_id => _client} ->
        {:ok, state}

      _ ->
        {:error, :not_joined}
    end
  end

  defp put_focus(state, client_id, item, note) do
    client = state.clients[client_id]

    if client.focus == item and client.note == note do
      state
    else
      client = %{client | focus: item, note: note}
      state = put_in(state.clients[client_id], client)
      upsert_row(state, client)
      broadcast(state, {:presence, client_list(state)})
      state
    end
  end

  defp valid_items(items) do
    if Enum.all?(items, &item?/1), do: :ok, else: {:error, :unknown_item}
  end

  defp valid_item(item, opts \\ [])
  defp valid_item(nil, allow_nil: true), do: :ok
  defp valid_item(item, _opts), do: if(item?(item), do: :ok, else: {:error, :unknown_item})

  defp settled?(%{verdict: verdict}) when verdict in [:applied, :dismissed], do: true
  defp settled?(_event), do: false

  defp remember(state, event) do
    seq = state.seq + 1
    event = Map.put(event, :at, DateTime.utc_now())
    %{state | seq: seq, history: Enum.take([{seq, event} | state.history], @history_cap)}
  end

  defp client_list(state) do
    local =
      state.clients
      |> Map.values()
      |> Enum.sort_by(& &1.joined_at, DateTime)
      |> Enum.map(fn client ->
        client
        |> Map.take([:id, :name, :client_kind, :mode, :focus, :note, :assistant_of])
        |> Map.put(:remote, false)
      end)

    local ++ (state.remote |> Map.values() |> Enum.sort_by(& &1.id))
  end

  defp broadcast(state, message) do
    Enum.each(state.clients, fn
      {_id, %Client{pid: nil}} -> :ok
      {_id, client} -> send(client.pid, {:review, state.tenant_id, message})
    end)
  end

  defp snapshot_of(state) do
    %{
      tenant_id: state.tenant_id,
      clients: client_list(state),
      proposals: state.proposals,
      activity: state.activity,
      seq: state.seq
    }
  end

  # ── the licence ─────────────────────────────────────────────────────────

  # Editing.Session's count: other users with a reviewing (`:edit`)
  # client here, and other instances' live user rows, read now.
  defp review_cap(state, actor) do
    if Licensing.feature_enabled?(:collaborative_editing) do
      :granted
    else
      me = actor_id(actor)

      local =
        for {_id, %Client{mode: :edit, client_kind: :user} = client} <- state.clients,
            actor_id(client.actor) != me,
            do: client.name

      remote =
        for row <- read_rows(state),
            row.mode == :edit,
            row.client_kind != :agent,
            row.instance_id != InstanceIdentity.id(),
            do: row.name

      case Enum.uniq(local ++ remote) do
        [] -> :granted
        names -> {:review_cap, names}
      end
    end
  end

  # ── other instances ─────────────────────────────────────────────────────

  defp beat(%{clients: clients} = state) when clients == %{}, do: state

  defp beat(state) do
    now = now_ms()

    state =
      state.clients
      |> Enum.filter(fn {_id, client} -> client.lease_until && client.lease_until < now end)
      |> Enum.reduce(state, fn {client_id, _client}, state ->
        Logger.info("Review session of tenant #{state.tenant_id}: lease of #{client_id} ran out")
        drop_client(state, client_id)
      end)

    Enum.each(state.clients, fn {_id, client} -> upsert_row(state, client) end)
    me = InstanceIdentity.id()

    remote =
      for row <- read_rows(state),
          row.instance_id != me,
          not Map.has_key?(state.clients, row.client_id),
          into: %{} do
        {row.client_id,
         %{
           id: row.client_id,
           name: row.name,
           client_kind: row.client_kind,
           mode: row.mode,
           focus: row.focus,
           note: nil,
           assistant_of: nil,
           remote: true
         }}
      end

    if remote != state.remote do
      state = %{state | remote: remote}
      broadcast(state, {:presence, client_list(state)})
      state
    else
      state
    end
  end

  defp upsert_row(state, client) do
    ClientRow
    |> Ash.Changeset.for_create(
      :upsert,
      %{
        tenant_id: state.tenant_id,
        kind: :review,
        document_id: @document_id,
        client_id: client.id,
        instance_id: InstanceIdentity.id(),
        name: client.name,
        client_kind: client.client_kind,
        mode: client.mode,
        focus: client.focus,
        last_seen: DateTime.utc_now()
      },
      system(state)
    )
    |> Ash.create()
    |> case do
      {:ok, _row} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Review session of tenant #{state.tenant_id}: client row of #{client.id} not written: " <>
            inspect(error)
        )
    end
  end

  defp read_rows(state) do
    ClientRow
    |> Ash.Query.for_read(:for_draft, %{kind: :review, document_id: @document_id}, system(state))
    |> Ash.read()
    |> case do
      {:ok, rows} ->
        rows

      {:error, error} ->
        Logger.error(
          "Review session of tenant #{state.tenant_id}: client rows not read: #{inspect(error)}"
        )

        []
    end
  end

  defp delete_row(state, client_id) do
    ClientRow
    |> Ash.Query.filter(
      kind == :review and document_id == ^@document_id and client_id == ^client_id
    )
    |> Ash.read(system(state))
    |> case do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          case Ash.destroy(row, system(state)) do
            :ok ->
              :ok

            {:error, error} ->
              Logger.warning(
                "Review session of tenant #{state.tenant_id}: client row #{client_id} " <>
                  "not deleted: #{inspect(error)}"
              )
          end
        end)

      {:error, error} ->
        Logger.warning(
          "Review session of tenant #{state.tenant_id}: client row of #{client_id} not read: " <>
            inspect(error)
        )
    end
  catch
    # The connection's owner went away mid-query: the pool exits the caller.
    :exit, reason ->
      Logger.warning(
        "Review session of tenant #{state.tenant_id}: client row of #{client_id} not deleted: " <>
          inspect(reason)
      )
  end

  defp schedule_idle(%{clients: clients, idle_timer: nil} = state) when clients == %{},
    do: %{state | idle_timer: Process.send_after(self(), :idle_stop, state.idle_ms)}

  defp schedule_idle(state), do: state

  defp cancel_idle(%{idle_timer: nil} = state), do: state

  defp cancel_idle(state) do
    Process.cancel_timer(state.idle_timer)
    %{state | idle_timer: nil}
  end

  # ── helpers ─────────────────────────────────────────────────────────────

  defp assistant_of(actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) -> actor_id(actor)
      _ -> nil
    end
  end

  defp actor_id(%{id: id}), do: id
  defp actor_id(_actor), do: nil

  defp identity(actor) do
    case actor_id(actor) do
      nil ->
        :nobody

      id ->
        key = ApiKey.from_actor(actor)
        {id, key && Map.get(key, :id)}
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp system(state), do: [actor: SystemActor.new(), tenant: state.tenant_id]
end
