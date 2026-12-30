defmodule Alternera.Editing.Session do
  @moduledoc """
  The editing session of one document: the one place its working copy
  lives while it is open, shared by every participant editing or watching it.

  One process per key `{tenant_id, kind, document_id}`
  (`Editing.Sessions`), registered in `Alternera.Editing.SessionRegistry`
  and started under `Editing.SessionSupervisor`. A participant joins with its
  pid and gets a snapshot; the session monitors the pid and sends it every
  change as `{:editing, key, message}`:

    * `{:ops, rev, [%{op:, by:, at:, rev:, participant_id:, participant_kind:, assistant_of:}]}` —
      operations applied, in order, and by whom; a participant applies `op` to
      its copy with `Editing.Document.apply/2`;
    * `{:resync, snapshot}` — replace the copy (after a save, *Take
      theirs*, or a write that lost the race to another instance);
    * `{:errors, errors}` — the save check's errors, by node id or field;
    * `{:diverged, info}` — the stored document changed outside the
      session (`info`: `by`, `at`, `version_id`);
    * `{:committed, info}` — the document was saved;
    * `{:presence, participants}` — local participants and, from their
      `Editing.Participant` rows, participants of other instances (`remote: true`),
      each with where it is and what it is typing in;
    * `{:activity, [entry]}` — an operation or an outside change was
      logged (a resync's snapshot carries the activity instead);
    * `{:changes, items}` — what the draft changes against the stored
      pipeline, and who changed each item (`Editing.DraftDiff`); sent when
      it changed;
    * `:discarded` — the draft is gone (discarded, or its document
      deleted); the session stops.

  ## Where everyone is

  Nothing is locked: two participants may change the same field, and the later
  change wins. What the session shares instead is where each participant is
  (`focus/4`: a node, and a field in it, or nil) and what it is typing in:
  an operation that sets a field (`Editing.Fields.keys_of/1`) marks its
  participant as typing in that field for `typing_ms` (default 3 s,
  `:editing_typing_ms`), renewed by each further change. Neither is
  persisted or logged. Mouse pointers and text carets (`cursor/4`) are
  passed straight on to the other participants and not kept at all.

  ## Lease participants (MCP agents)

  A participant without a process joins with `lease: true` (`"mcp:<uuid>"`).
  An agent that already holds one here (the same assistant conversation,
  else the same user with the same API key) gets that one back, renewed
  and in the mode it now asks for, so joining again never adds a second
  participant; another conversation or key is another agent. A lease
  participant gets no messages and asks instead, `changes_since/3` and
  `apply_many/4` answering with what others did since a revision it
  names, from a history of the last `ops_history` operations (default
  500), which a save, *Take theirs*, a discard or a resync clears (a
  revision older than the history gets a snapshot). Each call renews its
  lease (`lease_ms`, default 5 min); the heartbeat drops a lease not
  renewed. A lease participant may make `rate_per_s` calls a second (default
  20).

  ## Editors, watchers and the licence

  Without the `:collaborative_editing` gate a session takes one editing
  user, counting editors of other instances by their rows; a second is
  refused with `{:editor_cap, names}` and may watch. Agents (a participant
  whose actor is an API key) neither count nor are refused: one person
  plus their agents may edit without the gate. The gate is read at every
  join, so a lapse never throws anyone out.

  ## Other instances

  Every `heartbeat_ms` (default 15 s, `:editing_heartbeat_ms`) the
  session writes its participants' `Editing.Participant` rows, deletes the
  tenant's rows not seen for 90 seconds and reads the other instances'
  rows of its document. While any exist it reads the draft row every
  `poll_ms` (default 5 s, `:editing_poll_ms`) and resyncs its participants
  when another instance's session moved it.

  ## The draft row

  Every applied operation is written to the document's
  `Editing.Draft` before it is broadcast, with a compare-and-set on the
  row's `rev`. The row is what outlives the process: a session is never
  restarted (`:temporary`, `Editing.SessionSupervisor`), and the next one
  opened under the key resumes from it, while a crashed session's participants
  are told (`Editing.SessionWatch`) and join that one. The compare-and-set
  is what keeps two instances apart without a cluster: a session whose
  write finds the row moved (`Ash.Error.Changes.StaleRecord`) reloads it,
  applies the operation again on the fresh copy, and resyncs its participants.
  `rev` only increases; a save and *Take theirs* advance it too.

  ## Saving

  What differs between pipelines and tests (reading, checking, saving,
  the document and diff modules, versions, the topic outside writes are
  heard on) is the kind's module, `Editing.Kind.module/1`. The rest of
  this documentation says "pipeline" for either.

  `commit/3` runs the pipeline's own `:update` (or `:create`) action as
  the saving user, so every check, cache clear and version of a save
  happens as before. It is refused while the stored pipeline has moved
  since the draft started (`base_updated_at`), until a participant chooses
  *Take theirs* or *Overwrite* (`resolve_divergence/3`). The session
  hears of outside writes on `"pipelines:<tenant_id>"`
  (`Pipelines.Changes.ClearCacheAfterChange`); a draft without unsaved
  edits simply follows the stored document.

  The session stops `idle_ms` (default ten minutes, `:editing_idle_ms` in
  the application environment) after its last participant left, unless a
  process that can still open it holds it (`hold/1`, the Workbench for a tab
  not drawn). The draft row stays, except a new document's, which nobody
  could find again.

  A new pipeline's draft created or discarded ends for good: how goes in
  `Editing.EndedDrafts` before anyone hears of it, so its key can never be
  opened again as a blank draft (`Editing.Sessions.open/2`).
  """

  use GenServer, restart: :temporary

  require Logger
  require Ash.Query

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.Editing.Access, as: EditingAccess
  alias Alternera.Editing.Draft
  alias Alternera.Editing.DraftDiff
  alias Alternera.Editing.EndedDrafts
  alias Alternera.Editing.Errors.WriteRefused
  alias Alternera.Editing.Fields
  alias Alternera.Editing.Kind
  alias Alternera.Editing.Participant, as: ParticipantRow
  alias Alternera.InstanceIdentity
  alias Alternera.Licensing
  alias Alternera.Pipelines.LoopOrphans
  alias Alternera.SystemActor

  @call_timeout 15_000
  @default_idle_ms :timer.minutes(10)
  @default_heartbeat_ms 15_000
  @default_poll_ms 5_000
  @default_typing_ms 3_000
  @default_lease_ms :timer.minutes(5)
  @default_ops_history 500
  @default_rate_per_s 20
  @max_ops_per_call 100
  @activity_cap 50
  @persist_attempts 3

  defmodule Participant do
    @moduledoc false
    defstruct [
      :id,
      :pid,
      :ref,
      :actor,
      :name,
      :participant_kind,
      :mode,
      :focus,
      :field,
      :typing,
      :typing_ref,
      :lease_until,
      :joined_at,
      :note,
      # The user whose assistant this participant is (spec 057): set for a
      # conversation key, so that user's own editor need not toast its
      # changes while the sidebar already shows them.
      :assistant_of,
      calls: [],
      # A participant that writes but is told nothing (`join/3`'s `quiet:`):
      # the flow view, which redraws as an observer.
      quiet: false
    ]
  end

  defstruct [
    :key,
    :tenant_id,
    :kind,
    :document_id,
    :document,
    :rev,
    :dirty,
    :stored,
    :base_updated_at,
    :base_version_id,
    # When the draft row was made, the start of its editing round when its
    # log holds no save or discard (`DraftDiff.round_started_at/2`).
    :draft_inserted_at,
    :diverged,
    :idle_ms,
    :idle_timer,
    :heartbeat_ms,
    :poll_ms,
    :typing_ms,
    :lease_ms,
    :ops_history,
    :rate_per_s,
    :poll_timer,
    # The processes that hold the session open (`hold/1`), by monitor.
    holders: %{},
    seed: %{},
    # What a new document's changes are measured against: `seed` unless
    # the opener gave another (`base_seed`), as for a pipeline seeded from
    # an exchange or an operation, whose seeded fields are its changes.
    base_seed: nil,
    errors: %{},
    participants: %{},
    observers: %{},
    remote: %{},
    activity: [],
    log: [],
    history: [],
    history_from: 0,
    changes: [],
    base_cache: nil
  ]

  # ── API ─────────────────────────────────────────────────────────────────

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Joins `pid` (default the caller) as `actor`. `mode` is `:edit`
  (default) or `:watch`. Returns the participant id and a snapshot.

  `quiet: true` joins a participant that is sent no `{:editing, key, _}`
  messages: it applies, commits and discards like any other and shows in
  the presence, but learns of changes as an observer (`observe/2`). The
  flow view joins so: its process may also host the pipeline's editor
  (the Workbench), which would otherwise be handed every message twice.

  `replaces: participant_id` takes the place of a participant the same
  process holds, in the same call: the flow hands its draft to the editor
  so (`FlowParallel.set_layout/3`). The session is never without a
  participant in between, where it could idle out and take a new
  pipeline's draft with it, and nobody sees the two side by side. A
  participant of another process, or one not there, stays as it is.
  """
  @spec join(pid(), term(), keyword()) ::
          {:ok, String.t(), map()} | {:error, :denied | :unknown}
  def join(session, actor, opts \\ []) do
    GenServer.call(session, {:join, Keyword.put_new(opts, :pid, self()), actor}, @call_timeout)
  end

  @doc "Applies an operation (`Editing.Document`). Returns the new revision."
  @spec apply(pid(), String.t(), map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def apply(session, participant_id, op),
    do: GenServer.call(session, {:apply, participant_id, op}, @call_timeout)

  @doc """
  Where the participant is: a node id (`"meta"` for the pipeline's own fields,
  `"labels"` for a label) and the field in it, or nil for both.
  """
  @spec focus(pid(), String.t(), String.t() | nil, String.t() | nil) :: :ok
  def focus(session, participant_id, node, field \\ nil),
    do: GenServer.cast(session, {:focus, participant_id, node, field})

  @doc """
  What a lease participant (an agent) is working on, before its operations
  land: its place (`node`, `field`, as `focus/4`) and a short `note`
  ("translating the output"), shown to the others in its presence entry
  (`:note`). Its next applied operation moves it there and clears the
  note. Renews the lease.
  """
  @spec working_on(pid(), String.t(), String.t() | nil, String.t() | nil, String.t() | nil) ::
          :ok | {:error, term()}
  def working_on(session, participant_id, node, field, note) do
    note = if is_binary(note), do: note |> String.trim() |> String.slice(0, 200)
    GenServer.call(session, {:working_on, participant_id, node, field, note}, @call_timeout)
  end

  @doc """
  Where the participant's mouse pointer (`:pointer`) or text caret (`:caret`)
  is, passed on to the other participants as `{:cursor, info}`; nil when it has
  none. Not kept, not persisted: a participant sends it as it moves.
  """
  @spec cursor(pid(), String.t(), :pointer | :caret, map() | nil) :: :ok
  def cursor(session, participant_id, kind, position) when kind in [:pointer, :caret],
    do: GenServer.cast(session, {:cursor, participant_id, kind, position})

  @doc """
  Saves the working copy. `close: true` also leaves. `with:` a list of
  writes (`(-> {:ok, term} | {:error, term})`) that go with the save, run in
  the same transaction as its update: the first refusal rolls the save back
  and returns `{:error, {:with, index, reason}}` (a new document's create
  takes none). Returns
  `{:ok, %{version_id, pipeline_id, created, warnings}}` (`warnings`: the
  save's own, a list of strings), or
  `{:error, {:base_moved, info}}`, or the action's error.
  """
  @spec commit(pid(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def commit(session, participant_id, opts \\ []),
    do: GenServer.call(session, {:commit, participant_id, opts}, @call_timeout)

  @doc """
  Applies up to 100 operations from a lease participant, each on its own.
  Returns `results` (`:applied`, `:gone`, `{:invalid, msg}` or the
  refusal, one per operation), the new `rev`, and `others`: what other
  participants did after `base_rev` (or `snapshot` when that is older than the
  history).
  """
  @spec apply_many(pid(), String.t(), [map()], non_neg_integer()) ::
          {:ok, map()} | {:error, term()}
  def apply_many(session, participant_id, ops, base_rev),
    do: GenServer.call(session, {:apply_many, participant_id, ops, base_rev}, @call_timeout)

  @doc """
  What changed after `rev`: `{:ok, %{ops, rev, errors, changes, activity,
  participants, diverged}}`, or `{:resync, snapshot}` when `rev` is older than
  the history.
  """
  @spec changes_since(pid(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:resync, map()} | {:error, term()}
  def changes_since(session, participant_id, rev),
    do: GenServer.call(session, {:changes_since, participant_id, rev}, @call_timeout)

  @doc "After an outside change: `:take_theirs` (reload, edits lost) or `:overwrite` (save anyway)."
  @spec resolve_divergence(pid(), String.t(), :take_theirs | :overwrite) ::
          {:ok, map()} | {:error, term()}
  def resolve_divergence(session, participant_id, choice)
      when choice in [:take_theirs, :overwrite],
      do: GenServer.call(session, {:resolve, participant_id, choice}, @call_timeout)

  @doc "Drops the unsaved edits: the copy goes back to the stored document (a new one is deleted)."
  @spec discard(pid(), String.t()) :: :ok | {:error, term()}
  def discard(session, participant_id),
    do: GenServer.call(session, {:discard, participant_id}, @call_timeout)

  @doc """
  Keeps the session, and so a new document's draft, while the calling
  process lives, without being a participant: a Workbench tab that is open
  but not drawn has left, and is the only way back to that draft. Once per
  process, until `release/1` or its exit.
  """
  @spec hold(pid()) :: :ok
  def hold(session), do: GenServer.call(session, :hold, @call_timeout)

  @doc "Lets go of what `hold/1` held: without participants the session idles out again."
  @spec release(pid()) :: :ok
  def release(session), do: GenServer.cast(session, {:release, self()})

  @doc "Leaves the session."
  @spec leave(pid(), String.t()) :: :ok
  def leave(session, participant_id),
    do: GenServer.call(session, {:leave, participant_id}, @call_timeout)

  @doc """
  Whether `participant_id` is in the session and was joined by `actor`: the same
  user with the same API key (or none). Participant ids are shown to every
  participant, so an MCP token naming one proves nothing on its own.
  """
  @spec held_by?(pid(), String.t(), term()) :: boolean()
  def held_by?(session, participant_id, actor),
    do: GenServer.call(session, {:held_by?, participant_id, actor}, @call_timeout)

  @doc """
  The id of a participant `actor` joined to edit (`:edit` mode, as a user, not
  an assistant's or an API key's), or nil: whether that user has the
  draft open in an editor. The earliest joined when there are several
  (two browser tabs). Another surface of the same user (the flow view,
  `PipelinesLive.FlowState`) applies its operations as that participant, so
  they reach the open editor as the user's own edits. A surface that can
  do without the answer passes a short `timeout` and takes the exit.
  """
  @spec participant_of(pid(), term(), timeout()) :: String.t() | nil
  def participant_of(session, actor, timeout \\ @call_timeout),
    do: GenServer.call(session, {:participant_of, actor}, timeout)

  @doc """
  The ids of the participants process `pid` joined as (a page's own editors),
  none when it joined none. What tells a page's own places from another
  window of the same user, which `participant_of/3` does not: the flow view
  shows everyone in the draft but these (`FlowComponents.frame_presence/1`).
  """
  @spec participants_of_process(pid(), pid(), timeout()) :: [String.t()]
  def participants_of_process(session, pid, timeout \\ @call_timeout),
    do: GenServer.call(session, {:participants_of_process, pid}, timeout)

  @doc """
  Whether the draft holds nothing a save over the document would lose
  from anyone but `actor`'s user: no unsaved changes, no participant of another
  instance, and each of `participant_ids` (the people a caller found in the
  draft, `Editing.Sessions.participants/3`) a participant of this session and
  that user's own (a browser tab, or an assistant or key acting as them).
  A save then reaches the draft as a new base it takes quietly, so
  `Mcp.DraftGuard` lets it through.
  """
  @spec only_user_clean?(pid(), term(), [String.t()]) :: boolean()
  def only_user_clean?(session, actor, participant_ids),
    do: GenServer.call(session, {:only_user_clean?, actor, participant_ids}, @call_timeout)

  @doc """
  Has `pid` (default the caller) told `{:editing_observed, key}` whenever
  the draft changes (an operation applied, a resync, a commit, a discard)
  or someone joins or leaves it, until it is gone or `unobserve/2`. An
  observer is not a participant: nobody sees it, it holds no lease and
  it does not keep an idle session running. The flow view
  (`PipelinesLive.FlowState`) observes the draft it draws. The message
  carries nothing of the draft: the observer reads the snapshot itself.
  It is also told `{:editing_observed_presence, key}` when who is where or
  what the draft changes moves, which draws no draft again, and
  `{:editing_observed_ended, key, info}` when a new pipeline's draft is
  created or discarded and the session stops (`info`, `Editing.EndedDrafts`).
  A cast, so it returns at once even while the session is busy.
  """
  @spec observe(pid(), pid()) :: :ok
  def observe(session, pid \\ self()), do: GenServer.cast(session, {:observe, pid})

  @doc "Stops telling `pid` (default the caller) about the draft's changes."
  @spec unobserve(pid(), pid()) :: :ok
  def unobserve(session, pid \\ self()), do: GenServer.cast(session, {:unobserve, pid})

  @doc "The session's current state, as a join returns it."
  @spec snapshot(pid(), timeout()) :: map()
  def snapshot(session, timeout \\ @call_timeout),
    do: GenServer.call(session, :snapshot, timeout)

  # ── lifecycle ───────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    {tenant_id, kind, document_id} = key = Keyword.fetch!(opts, :key)
    Process.put(:"$callers", Keyword.get(opts, :callers, []))
    Enum.each(Keyword.get(opts, :pdict, []), fn {k, v} -> Process.put(k, v) end)

    # Read through `ScopedEnv` (after `$callers` is set above), so an async
    # test can hold its own sessions' timings; outside the test build it is
    # `Application.get_env/3`.
    setting = fn name, env, default ->
      Keyword.get_lazy(opts, name, fn -> Alternera.ScopedEnv.get(env, default) end)
    end

    state = %__MODULE__{
      key: key,
      seed: Keyword.get(opts, :seed, %{}),
      base_seed: Keyword.get(opts, :base_seed),
      tenant_id: tenant_id,
      kind: kind,
      document_id: document_id,
      idle_ms: setting.(:idle_ms, :editing_idle_ms, @default_idle_ms),
      heartbeat_ms: setting.(:heartbeat_ms, :editing_heartbeat_ms, @default_heartbeat_ms),
      poll_ms: setting.(:poll_ms, :editing_poll_ms, @default_poll_ms),
      typing_ms: setting.(:typing_ms, :editing_typing_ms, @default_typing_ms),
      lease_ms: setting.(:lease_ms, :editing_lease_ms, @default_lease_ms),
      ops_history: setting.(:ops_history, :editing_ops_history, @default_ops_history),
      rate_per_s: setting.(:rate_per_s, :editing_rate_per_s, @default_rate_per_s)
    }

    case load(state) do
      {:ok, state} ->
        Phoenix.PubSub.subscribe(Alternera.PubSub, kind_of(state).topic(tenant_id))
        Process.send_after(self(), :heartbeat, state.heartbeat_ms)
        {:ok, schedule_idle(state)}

      {:error, reason} ->
        Logger.error("Editing session #{inspect(key)} could not load: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:join, opts, actor}, _from, state) do
    mode = Keyword.get(opts, :mode, :edit)
    access = join_access(state, mode, actor)

    if access == :granted do
      participant = join_participant(state, opts, actor)

      participant = %{
        participant
        | actor: actor,
          name: display_name(actor),
          participant_kind: if(ApiKey.from_actor(actor), do: :agent, else: :user),
          assistant_of: assistant_of(actor),
          mode: mode,
          joined_at: participant.joined_at || DateTime.utc_now()
      }

      state = drop_replaced(state, Keyword.get(opts, :replaces), participant.pid)

      state =
        cancel_idle(%{
          state
          | participants: Map.put(state.participants, participant.id, participant)
        })

      upsert_row(state, participant)
      broadcast(state, {:presence, participant_list(state)})
      notify_observers(state)
      {:reply, {:ok, participant.id, snapshot_of(state)}, state}
    else
      Logger.warning(
        "Editing session #{inspect(state.key)}: #{mode} refused for #{inspect(actor_id(actor))} (#{inspect(access)})"
      )

      {:reply, {:error, access}, state}
    end
  end

  def handle_call({:apply, participant_id, op}, _from, state) do
    with {:ok, state} <- leased(state, participant_id),
         {:ok, participant} <- editor(state, participant_id) do
      case do_apply(state, participant, op) do
        {:ok, state} -> {:reply, {:ok, state.rev}, state}
        {:error, reason, state} -> {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:apply_many, participant_id, ops, base_rev}, _from, state)
      when is_list(ops) and is_integer(base_rev) do
    with {:ok, state} <- leased(state, participant_id),
         :ok <- not_too_many(state, participant_id, ops) do
      {results, state} =
        case editor(state, participant_id) do
          {:ok, participant} ->
            Enum.map_reduce(ops, state, fn op, state ->
              case do_apply(state, participant, op) do
                {:ok, state} -> {:applied, state}
                {:error, reason, state} -> {reason, state}
              end
            end)

          {:error, reason} ->
            Logger.warning(
              "Editing session #{inspect(state.key)}: #{length(ops)} operations from #{participant_id} refused: #{inspect(reason)}"
            )

            {Enum.map(ops, fn _op -> reason end), state}
        end

      state = follow_agent(state, participant_id, ops, results)

      reply =
        Map.merge(
          %{results: results, rev: state.rev},
          others_since(state, participant_id, base_rev)
        )

      {:reply, {:ok, reply}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:working_on, participant_id, node, field, note}, _from, state) do
    case leased(state, participant_id) do
      {:ok, state} ->
        participant = Map.fetch!(state.participants, participant_id)
        participant = %{participant | focus: node, field: field, note: note}
        state = %{state | participants: Map.put(state.participants, participant_id, participant)}
        broadcast(state, {:presence, participant_list(state)})
        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:changes_since, participant_id, rev}, _from, state) when is_integer(rev) do
    case leased(state, participant_id) do
      {:ok, state} ->
        if rev >= history_floor(state) do
          ops = state.history |> Enum.filter(&(&1.rev > rev)) |> Enum.reverse()

          {:reply,
           {:ok,
            %{
              ops: Enum.map(ops, &Map.delete(&1, :participant_id)),
              rev: state.rev,
              errors: state.errors,
              changes: state.changes,
              activity: state.activity,
              participants: participant_list(state),
              diverged: state.diverged
            }}, state}
        else
          {:reply, {:resync, snapshot_of(state)}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:commit, participant_id, opts}, _from, state) do
    with {:ok, state} <- leased(state, participant_id),
         {:ok, participant} <- editor(state, participant_id) do
      commit_as(state, participant, participant_id, opts)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:resolve, participant_id, :overwrite}, from, state),
    do: handle_call({:commit, participant_id, [force: true]}, from, state)

  def handle_call({:resolve, participant_id, :take_theirs}, _from, state) do
    with {:ok, participant} <- editor(state, participant_id),
         {:ok, next} <- take_stored(state, "take theirs", participant.name) do
      # Taking theirs drops the draft's changes, as a discard does.
      clear_loop_orphans(state)
      {:reply, {:ok, snapshot_of(next)}, next}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:discard, participant_id}, _from, state) do
    case editor(state, participant_id) do
      {:ok, participant} -> discard_draft(state, participant)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:hold, {pid, _tag}, state) do
    if pid in Map.values(state.holders) do
      {:reply, :ok, state}
    else
      holders = Map.put(state.holders, Process.monitor(pid), pid)
      {:reply, :ok, cancel_idle(%{state | holders: holders})}
    end
  end

  def handle_call({:leave, participant_id}, _from, state) do
    state = drop_participant(state, participant_id)
    {:reply, :ok, schedule_idle(state)}
  end

  def handle_call(:snapshot, _from, state), do: {:reply, snapshot_of(state), state}

  def handle_call({:participant_of, actor}, _from, state) do
    me = identity(actor)

    id =
      if me != :nobody do
        state.participants
        |> Map.values()
        |> Enum.sort_by(& &1.joined_at, DateTime)
        |> Enum.find_value(fn
          %Participant{mode: :edit, participant_kind: :user, assistant_of: nil, actor: actor} =
              participant ->
            if identity(actor) == me, do: participant.id

          _other ->
            nil
        end)
      end

    {:reply, id, state}
  end

  def handle_call({:participants_of_process, pid}, _from, state) do
    ids = for {id, %Participant{pid: ^pid}} <- state.participants, do: id
    {:reply, ids, state}
  end

  def handle_call({:only_user_clean?, actor, participant_ids}, _from, state) do
    user = actor_id(actor)

    own? = fn id ->
      case Map.fetch(state.participants, id) do
        {:ok, participant} -> actor_id(participant.actor) == user
        :error -> false
      end
    end

    clean? =
      user != nil and participant_ids != [] and not unsaved?(state) and state.remote == %{} and
        Enum.all?(participant_ids, own?) and
        Enum.all?(Map.values(state.participants), &(actor_id(&1.actor) == user))

    {:reply, clean?, state}
  end

  def handle_call({:held_by?, participant_id, actor}, _from, state) do
    held? =
      case state.participants do
        %{^participant_id => %Participant{actor: joined}} ->
          identity(actor) != :nobody and identity(joined) == identity(actor)

        _ ->
          false
      end

    {:reply, held?, state}
  end

  @impl true
  # Casts: the observer (a LiveView mounting, a Workbench tab drawn) never
  # waits on a session busy with something else.
  def handle_cast({:release, pid}, state) do
    {released, holders} = Enum.split_with(state.holders, fn {_ref, holder} -> holder == pid end)
    for {ref, _pid} <- released, do: Process.demonitor(ref, [:flush])
    {:noreply, schedule_idle(%{state | holders: Map.new(holders)})}
  end

  def handle_cast({:observe, pid}, state) do
    if Enum.any?(state.observers, fn {_ref, observer} -> observer == pid end) do
      {:noreply, state}
    else
      ref = Process.monitor(pid)
      {:noreply, %{state | observers: Map.put(state.observers, ref, pid)}}
    end
  end

  def handle_cast({:unobserve, pid}, state) do
    {gone, kept} = Enum.split_with(state.observers, fn {_ref, observer} -> observer == pid end)
    Enum.each(gone, fn {ref, _pid} -> Process.demonitor(ref, [:flush]) end)
    {:noreply, %{state | observers: Map.new(kept)}}
  end

  def handle_cast({:focus, participant_id, node, field}, state) do
    case state.participants do
      %{^participant_id => %Participant{focus: ^node, field: ^field}} ->
        {:noreply, state}

      %{^participant_id => participant} ->
        participant = %{participant | focus: node, field: field}
        state = %{state | participants: Map.put(state.participants, participant_id, participant)}
        broadcast(state, {:presence, participant_list(state)})
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_cast({:cursor, participant_id, kind, position}, state) do
    case state.participants do
      %{^participant_id => participant} ->
        message =
          {:cursor,
           %{
             participant_id: participant_id,
             name: participant.name,
             kind: kind,
             position: position
           }}

        Enum.each(state.participants, fn
          {^participant_id, _participant} -> :ok
          {_id, %Participant{pid: nil}} -> :ok
          {_id, %Participant{quiet: true}} -> :ok
          {_id, other} -> send(other.pid, {:editing, state.key, message})
        end)

        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{holders: holders} = state)
      when is_map_key(holders, ref),
      do: {:noreply, schedule_idle(%{state | holders: Map.delete(holders, ref)})}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.participants, fn {_id, participant} -> participant.ref == ref end) do
      {participant_id, _participant} ->
        {:noreply, state |> drop_participant(participant_id) |> schedule_idle()}

      nil ->
        {:noreply, %{state | observers: Map.delete(state.observers, ref)}}
    end
  end

  def handle_info(:heartbeat, state) do
    Process.send_after(self(), :heartbeat, state.heartbeat_ms)
    {:noreply, beat(state)}
  end

  def handle_info(:poll, state), do: {:noreply, poll(%{state | poll_timer: nil})}

  def handle_info({:typing_done, participant_id, ref}, state) do
    case state.participants do
      %{^participant_id => %Participant{typing_ref: ^ref} = participant} ->
        participant = %{participant | typing: nil, typing_ref: nil}
        state = %{state | participants: Map.put(state.participants, participant_id, participant)}
        broadcast(state, {:presence, participant_list(state)})
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  # A pipeline never saved has no way back to its draft once its last
  # editor is gone (its key is random), so the draft goes with the session.
  def handle_info(:idle_stop, state) do
    cond do
      state.participants != %{} or state.holders != %{} ->
        {:noreply, state}

      new_document?(state) ->
        destroy_draft(state)
        {:stop, :normal, state}

      true ->
        {:stop, :normal, state}
    end
  end

  # A write or a destroy of a stored document of this kind, outside the
  # session (`Editing.Kind.outside/3`). The topic carries every write of the
  # kind in the tenant; only one of this session's own record is read again.
  def handle_info(message, state)
      when is_tuple(message) and
             elem(message, 0) in [
               :pipeline_changed,
               :pipelines_deleted,
               :test_changed,
               :tests_deleted,
               :api_definition_changed,
               :api_definitions_deleted,
               :request_draft_changed,
               :request_draft_deleted
             ] do
    case kind_of(state).outside(message, state.tenant_id, stored_id(state)) do
      :changed -> {:noreply, follow_stored(state)}
      :deleted -> follow_deleted(state)
      :other -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp commit_as(state, participant, participant_id, opts) do
    case save(state, participant, opts) do
      {:ok, info, state} ->
        state =
          if Keyword.get(opts, :close, false),
            do: drop_participant(state, participant_id),
            else: state

        if info.created,
          do: {:stop, :normal, {:ok, info}, state},
          else: {:reply, {:ok, info}, schedule_idle(state)}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp discard_draft(state, participant) do
    if new_document?(state) do
      destroy_draft(state)
      end_new_draft(state, :discarded, participant, :discarded)
      clear_loop_orphans(state)
      {:stop, :normal, :ok, state}
    else
      case take_stored(state, "discard", participant.name) do
        {:ok, next} ->
          clear_loop_orphans(state)
          {:reply, :ok, next}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  # What Make it a pipeline made for the draft goes with it, on a discard
  # or Take theirs: in this editing round, since the last save, discard or
  # Take theirs, not an earlier round's.
  defp clear_loop_orphans(%{kind: kind} = state) when kind in [:pipeline, "pipeline"] do
    LoopOrphans.clear(state.document, state.tenant_id,
      made_after: DraftDiff.round_started_at(state.log, state.draft_inserted_at)
    )
  end

  defp clear_loop_orphans(_state), do: :ok

  # ── loading ─────────────────────────────────────────────────────────────

  defp load(state) do
    with {:ok, stored} <- read_stored(state),
         :ok <-
           if(stored == nil and not new_document?(state), do: {:error, :not_found}, else: :ok),
         {:ok, draft} <- find_or_start_draft(state, stored) do
      state =
        %{state | stored: stored}
        |> from_draft(draft)
        |> then(&if(&1.diverged == nil, do: check_base(&1, stored), else: &1))

      {:ok, revalidate(state)}
    end
  end

  defp from_draft(state, draft) do
    %{
      state
      | document: draft_document(state, draft),
        rev: draft.rev,
        dirty: draft.dirty,
        base_updated_at: draft.base_updated_at,
        base_version_id: draft.base_version_id,
        draft_inserted_at: draft.inserted_at,
        activity: Enum.take(draft.log || [], -@activity_cap),
        log: draft.log || [],
        history: [],
        history_from: draft.rev,
        diverged:
          draft.diverged_at &&
            %{by: draft.diverged_by, at: draft.diverged_at, version_id: nil, by_user_id: nil}
    }
  end

  # A draft outlives releases: one started before a field existed has no key
  # for it, and a nil there is a value the save refuses. Such a field takes the
  # stored document's value, which is no change to the draft.
  defp draft_document(%{stored: nil}, draft), do: draft.document

  defp draft_document(state, draft),
    do: state.stored |> document_of(state).from_stored() |> Map.merge(draft.document)

  # A draft found at load whose stored document moved while no session ran.
  defp check_base(state, nil), do: state

  defp check_base(state, stored) do
    cond do
      same_time?(stored.updated_at, state.base_updated_at) -> state
      # Its changes are not known yet: they are read against the stored
      # document, which has moved.
      state.dirty -> mark_diverged(state)
      true -> rebase_quietly(state, stored)
    end
  end

  defp find_or_start_draft(state, stored) do
    case read_draft(state) do
      {:ok, nil} -> start_draft(state, stored)
      other -> other
    end
  end

  defp start_draft(state, stored) do
    {document, base_updated_at, base_version_id} =
      case stored do
        nil ->
          {document_of(state).new(state.seed), nil, nil}

        stored ->
          {document_of(state).from_stored(stored), stored.updated_at,
           latest_version(state)[:version_id]}
      end

    Draft
    |> Ash.Changeset.for_create(:start, %{
      tenant_id: state.tenant_id,
      kind: state.kind,
      document_id: state.document_id,
      document: document,
      # A new document seeded apart from its base starts with unsaved
      # changes: what the seed filled in is there to be saved.
      dirty: stored == nil and seeded_apart?(state),
      base_updated_at: base_updated_at,
      base_version_id: base_version_id
    })
    |> Ash.create(system(state))
    |> case do
      {:ok, draft} ->
        {:ok, draft}

      {:error, error} ->
        # Another instance's session may have started it first.
        case read_draft(state) do
          {:ok, %Draft{} = draft} ->
            {:ok, draft}

          _ ->
            Logger.error(
              "Editing session #{inspect(state.key)}: draft not started: #{inspect(error)}"
            )

            {:error, error}
        end
    end
  end

  defp read_draft(state) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: state.kind, document_id: state.document_id})
    |> Ash.read_one(system(state))
    |> case do
      {:ok, draft} ->
        {:ok, draft}

      {:error, error} ->
        Logger.error("Editing session #{inspect(state.key)}: draft not read: #{inspect(error)}")
        {:error, error}
    end
  end

  defp read_stored(%{document_id: "new:" <> _}), do: {:ok, nil}

  defp read_stored(state) do
    case Ash.get(
           kind_of(state).resource(),
           state.document_id,
           Keyword.put(system(state), :not_found_error?, false)
         ) do
      {:ok, stored} ->
        {:ok, stored}

      {:error, error} ->
        Logger.error(
          "Editing session #{inspect(state.key)}: #{kind_of(state).noun()} not read: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # ── applying ────────────────────────────────────────────────────────────

  # Writes the operation to the draft row. A row another instance moved is
  # reloaded and the operation applied again on it.
  defp persist(state, participant, op, document, applied, attempts) do
    rev = state.rev + 1
    entry = entry(participant, applied, rev)

    case update_draft(state, :apply_op, %{
           base_rev: state.rev,
           document: document,
           entry: entry,
           last_editor: participant.name
         }) do
      {:ok, _draft} ->
        {:ok, %{state | document: document, rev: rev, dirty: true},
         {:ops,
          [
            %{
              op: applied,
              by: participant.name,
              at: now_iso(),
              rev: rev,
              participant_id: participant.id,
              participant_kind: participant.participant_kind,
              assistant_of: participant.assistant_of
            }
          ]}, entry}

      {:error, :stale} when attempts > 1 ->
        :telemetry.execute([:alternera, :editing, :resync], %{count: 1}, %{
          tenant_id: state.tenant_id
        })

        case read_draft(state) do
          {:ok, %Draft{} = draft} ->
            reapply(from_draft(state, draft), participant, op, attempts - 1)

          {:ok, nil} ->
            {:error, :draft_missing}

          {:error, _error} ->
            {:error, :not_saved}
        end

      {:error, :stale} ->
        Logger.error(
          "Editing session #{inspect(state.key)}: draft kept moving, operation dropped"
        )

        {:error, :busy}

      {:error, error} ->
        Logger.error(
          "Editing session #{inspect(state.key)}: draft write failed: #{inspect(error)}"
        )

        {:error, :not_saved}
    end
  end

  # The operation again, on the row as another instance left it.
  defp reapply(state, participant, op, attempts) do
    case document_of(state).apply(state.document, op) do
      {:ok, document, applied} ->
        case persist(state, participant, op, document, applied, attempts) do
          {:ok, state, _how, entry} -> {:ok, state, :resync, entry}
          other -> other
        end

      {:error, reason} ->
        # The operation no longer applies to the row as it is now.
        broadcast(state, {:resync, snapshot_of(state)})
        {:error, reason, state}
    end
  end

  defp announce(state, {:ops, ops}) do
    broadcast(state, {:ops, state.rev, ops})
    state
  end

  defp announce(state, :resync) do
    broadcast(state, {:resync, snapshot_of(state)})
    state
  end

  defp entry(participant, op, rev) do
    # What and where, never a value: settings can hold secrets. A new
    # node's id and a renamed node's new id are names, not values, and are
    # what lets `Editing.DraftDiff` tell who added or renamed it.
    %{
      "at" => now_iso(),
      "by" => participant.name,
      "participant_kind" => Atom.to_string(participant.participant_kind),
      "type" => op["type"],
      "target" => op["id"] || op["list"] || op["owner"] || op["key"],
      "field" => op["field"],
      "rev" => rev
    }
    |> put_name(op)
  end

  defp put_name(entry, %{"type" => "insert_node", "node" => %{"id" => id}}) when is_binary(id),
    do: Map.put(entry, "node", id)

  defp put_name(entry, %{"type" => "set_node", "field" => "step_id", "value" => id})
       when is_binary(id),
       do: Map.put(entry, "to", id)

  # A test's request header or query parameter is addressed by its name.
  defp put_name(entry, %{"type" => type, "name" => name})
       when type in ["set_entry", "remove_entry"] and is_binary(name),
       do: Map.put(entry, "name", name)

  defp put_name(entry, %{"type" => "rename_entry", "from" => from, "to" => to})
       when is_binary(from) and is_binary(to),
       do: entry |> Map.put("name", from) |> Map.put("to", to)

  defp put_name(entry, _op), do: entry

  # The save check, as the editor shows it: messages by node id, else by
  # field.
  defp revalidate(state) do
    errors =
      try do
        kind_of(state).validate(state.document, state.stored, state.tenant_id)
      rescue
        error ->
          Logger.error(
            "Editing session #{inspect(state.key)}: validation raised: " <>
              Exception.format(:error, error, __STACKTRACE__)
          )

          state.errors
      end

    if errors != state.errors, do: broadcast(state, {:errors, errors})
    rechange(%{state | errors: errors})
  end

  # What the draft changes against the stored pipeline, and who changed
  # what (`Editing.DraftDiff`); sent when it changed.
  defp rechange(state) do
    {base, cache} = base_document(state)
    changes = kind_of(state).draft_diff(base, state.document, state.log)
    if changes != state.changes, do: broadcast(state, {:changes, changes})
    %{state | changes: changes, base_cache: cache}
  end

  # The stored pipeline as a document, rebuilt only when it changed.
  defp base_document(%{stored: nil} = state) do
    case state.base_cache do
      {:new, doc} -> {doc, state.base_cache}
      _ -> new_base(state) |> document_of(state).new() |> then(&{&1, {:new, &1}})
    end
  end

  defp base_document(%{stored: stored} = state) do
    case state.base_cache do
      {%DateTime{} = at, doc} when at == stored.updated_at -> {doc, state.base_cache}
      _ -> stored |> document_of(state).from_stored() |> then(&{&1, {stored.updated_at, &1}})
    end
  end

  # The seed a new document's changes are read against (`base_seed`).
  defp new_base(%{base_seed: nil, seed: seed}), do: seed
  defp new_base(%{base_seed: base_seed}), do: base_seed

  defp seeded_apart?(%{base_seed: nil}), do: false

  defp seeded_apart?(state),
    do: document_of(state).new(state.seed) != document_of(state).new(state.base_seed)

  # ── saving ──────────────────────────────────────────────────────────────

  # `opts`: `force` (save over a stored document that moved) and
  # `context`, the action's changeset context (the tests editor names the
  # source a masked value is restored from, `RestoreMaskedWrites`).
  defp save(state, participant, opts) do
    case kind_of(state).refuse_save(state.document, state.stored, state.tenant_id) do
      :ok ->
        if new_document?(state),
          do: create(state, participant, opts),
          else: update(state, participant, opts)

      {:error, error} ->
        Logger.warning("Editing session #{inspect(state.key)}: save refused: #{inspect(error)}")
        {:error, error, state}
    end
  end

  # The save's changeset context: the caller's, plus the saving participant's
  # page as the change origin (`Changes.Meta`), so the list under that
  # editor does not mark its own save as someone else's (spec 061). A lease
  # (MCP) participant has no page, and its save is marked everywhere.
  defp save_context(participant, opts) do
    context = Keyword.get(opts, :context, %{})

    case participant.pid do
      pid when is_pid(pid) -> Map.put_new(context, :change_origin, pid)
      nil -> context
    end
  end

  defp create(state, participant, opts) do
    # A field the draft leaves empty takes the action's default.
    attrs =
      state.document
      |> document_of(state).to_stored()
      |> Map.reject(fn {_field, value} -> is_nil(value) end)
      |> Map.put(:tenant_id, state.tenant_id)

    kind_of(state).resource()
    |> Ash.Changeset.for_create(:create, attrs,
      actor: participant.actor,
      tenant: state.tenant_id,
      context: save_context(participant, opts)
    )
    |> Ash.create()
    |> case do
      {:ok, created} ->
        destroy_draft(state)

        info = saved_info(state, created, nil, true, participant)

        end_new_draft(state, {:created, to_string(created.id)}, participant, {:committed, info})
        {:ok, info, state}

      {:error, error} ->
        Logger.warning("Editing session #{inspect(state.key)}: create refused: #{inspect(error)}")
        {:error, error, state}
    end
  end

  defp update(state, participant, opts) do
    with {:ok, %{} = current} <- read_stored(state),
         :ok <- base_unchanged(state, current, Keyword.get(opts, :force, false)) do
      attrs =
        state.document
        |> kind_of(state).update_attrs(document_of(state).from_stored(current))
        |> Map.put(:expected_updated_at, current.updated_at)

      current
      |> Ash.Changeset.for_update(:update, attrs,
        actor: participant.actor,
        context: save_context(participant, opts)
      )
      |> update_with(Keyword.get(opts, :with, []), kind_of(state))
      |> case do
        {:ok, updated} ->
          saved(state, current, updated)
          state = %{state | stored: updated}
          version_id = latest_version(state)[:version_id]

          case rebase(state, updated, version_id, participant.name, "save") do
            {:ok, state} ->
              info = saved_info(state, updated, version_id, false, participant)

              broadcast(state, {:committed, info})
              broadcast(state, {:resync, snapshot_of(state)})
              {:ok, info, state}

            {:error, reason} ->
              {:error, reason, state}
          end

        {:error, error} ->
          if kind_of(state).stale?(error) do
            # Written in between the check above and the update.
            Logger.warning(
              "Editing session #{inspect(state.key)}: save refused, the #{kind_of(state).noun()} moved"
            )

            state = mark_diverged(state)
            {:error, {:base_moved, state.diverged}, state}
          else
            Logger.warning(
              "Editing session #{inspect(state.key)}: save refused: #{inspect(error)}"
            )

            {:error, error, state}
          end
      end
    else
      {:ok, nil} ->
        {:error, :not_found, state}

      {:error, {:base_moved, info}} ->
        Logger.warning(
          "Editing session #{inspect(state.key)}: save refused, the #{kind_of(state).noun()} moved"
        )

        {:error, {:base_moved, info}, mark_diverged(state)}

      {:error, error} ->
        {:error, error, state}
    end
  end

  # The save's update and the writes that go with it (`commit/3`'s `with`),
  # in one transaction: the first refusal rolls them all back and is
  # returned as `{:with, index, reason}`.
  defp update_with(changeset, [], _kind), do: Ash.update(changeset)

  # The save and the writes that go with it in one transaction. Their
  # changesets defer what their actions do after a transaction (the kind's
  # `in_transaction_context/0`): it runs once this one committed, the save's
  # through the kind's `committed/2`, each write's as the function it
  # answered with, and not at all on a rollback.
  defp update_with(changeset, writes, kind) do
    changeset =
      if function_exported?(kind, :in_transaction_context, 0),
        do: Ash.Changeset.set_context(changeset, kind.in_transaction_context()),
        else: changeset

    [changeset.resource, Draft]
    |> Ash.transact(fn ->
      with {:ok, updated} <- Ash.update(changeset),
           {:ok, after_commit} <- run_writes(writes) do
        {updated, after_commit}
      end
    end)
    |> case do
      {:ok, {updated, after_commit}} ->
        if function_exported?(kind, :committed, 2), do: kind.committed(changeset, updated)
        Enum.each(after_commit, & &1.())
        {:ok, updated}

      {:error, %WriteRefused{index: index, reason: reason}} ->
        {:error, {:with, index, reason}}

      {:error, %{errors: [_ | _] = errors} = error} ->
        case Enum.find(errors, &match?(%WriteRefused{}, &1)) do
          %WriteRefused{index: index, reason: reason} -> {:error, {:with, index, reason}}
          nil -> {:error, error}
        end

      other ->
        other
    end
  end

  # Each write answers `{:ok, after_commit}`, a function to run once the
  # transaction committed, or `{:ok, anything}` for nothing to run.
  defp run_writes(writes) do
    writes
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {write, index}, {:ok, after_commit} ->
      case write.() do
        {:ok, fun} when is_function(fun, 0) ->
          {:cont, {:ok, after_commit ++ [fun]}}

        {:ok, _result} ->
          {:cont, {:ok, after_commit}}

        {:error, reason} ->
          Logger.warning(
            "Editing session: accompanying write #{index} refused: #{inspect(reason)}"
          )

          {:halt, {:error, WriteRefused.exception(index: index, reason: reason)}}
      end
    end)
  end

  # The kind's follow-up to a save (`Editing.Kind`'s `saved/3`), before the
  # rebase clears the log it reads the renames from.
  defp saved(state, before, saved) do
    kind = kind_of(state)

    if function_exported?(kind, :saved, 3),
      do: Kernel.apply(kind, :saved, [before, saved, state.log])

    :ok
  end

  defp base_unchanged(_state, _current, true), do: :ok

  defp base_unchanged(state, current, false) do
    if same_time?(current.updated_at, state.base_updated_at),
      do: :ok,
      else:
        {:error,
         {:base_moved, latest_version(state) || %{by: "someone", at: nil, version_id: nil}}}
  end

  defp take_stored(state, why, by) do
    case read_stored(state) do
      {:ok, %{} = stored} ->
        state = %{state | stored: stored}

        with {:ok, state} <-
               rebase(state, stored, latest_version(state)[:version_id], by, why) do
          broadcast(state, {:resync, snapshot_of(state)})
          {:ok, state}
        end

      {:ok, nil} ->
        {:error, :not_found}

      error ->
        error
    end
  end

  # The draft back on the stored document: rev advanced, nothing unsaved.
  defp rebase(state, stored, version_id, by, why) do
    document = document_of(state).from_stored(stored)
    entry = %{"at" => now_iso(), "by" => by, "type" => why, "rev" => state.rev + 1}

    case update_draft(state, :rebase, %{
           base_rev: state.rev,
           document: document,
           base_updated_at: stored.updated_at,
           base_version_id: version_id,
           entry: entry,
           last_editor: by
         }) do
      {:ok, _draft} ->
        state = %{
          state
          | document: document,
            rev: state.rev + 1,
            dirty: false,
            base_updated_at: stored.updated_at,
            base_version_id: version_id,
            diverged: nil,
            history: [],
            history_from: state.rev + 1
        }

        # Every rebase is followed by a resync, whose snapshot carries it.
        {:ok, state |> log_activity(entry, :resync) |> revalidate()}

      {:error, :stale} ->
        case read_draft(state) do
          {:ok, %Draft{} = draft} -> rebase(from_draft(state, draft), stored, version_id, by, why)
          {:ok, nil} -> {:error, :draft_missing}
          {:error, _error} -> {:error, :not_saved}
        end

      {:error, error} ->
        Logger.error(
          "Editing session #{inspect(state.key)}: draft rebase failed: #{inspect(error)}"
        )

        {:error, :not_saved}
    end
  end

  # ── outside changes ─────────────────────────────────────────────────────

  defp follow_stored(state) do
    if new_document?(state) do
      state
    else
      case read_stored(state) do
        {:ok, %{} = stored} ->
          if same_time?(stored.updated_at, state.base_updated_at),
            do: state,
            else: follow_moved(state, stored)

        _ ->
          state
      end
    end
  end

  # The draft row, when the save that wrote `stored` also carried a rename
  # into it (`Draft`'s `:carry_rename`): its base is already `stored` and
  # its rev past the session's. nil otherwise.
  defp carried(state, stored) do
    case read_draft(state) do
      {:ok, %Draft{} = draft} ->
        if draft.rev > state.rev and same_time?(draft.base_updated_at, stored.updated_at),
          do: draft

      _none ->
        nil
    end
  end

  defp follow_moved(state, stored) do
    case carried(state, stored) do
      %Draft{} = draft ->
        state = from_draft(%{state | stored: stored}, draft)
        broadcast(state, {:resync, snapshot_of(state)})
        revalidate(state)

      nil ->
        cond do
          unsaved?(state) and state.diverged == nil -> mark_diverged(%{state | stored: stored})
          unsaved?(state) -> rechange(%{state | stored: stored})
          true -> rebase_quietly(state, stored)
        end
    end
  end

  # A stored document of this kind was destroyed; if it was this one, the
  # session's participants are told and it ends.
  defp follow_deleted(state) do
    if new_document?(state) do
      {:noreply, state}
    else
      case read_stored(state) do
        {:ok, nil} ->
          broadcast(state, :discarded)
          {:stop, :normal, state}

        _ ->
          {:noreply, state}
      end
    end
  end

  # Whether the draft holds something a save of the stored document
  # elsewhere would lose. `dirty` stays set once anyone wrote, even when the
  # writes put the draft back as it was saved; what it changes
  # (`Editing.DraftDiff`, `rechange/1`) says whether anything is left. The
  # pipeline editors say "No unsaved changes" by the same measure. The test
  # editor judges by `dirty` alone, so a test draft keeps that measure here
  # too: once written, it stays unsaved until it is saved or discarded.
  defp unsaved?(%{kind: kind} = state) when kind in [:pipeline, "pipeline", :request_draft],
    do: state.dirty and state.changes not in [nil, []]

  defp unsaved?(state), do: state.dirty

  defp rebase_quietly(state, stored) do
    state = %{state | stored: stored}

    case rebase(
           state,
           stored,
           latest_version(state)[:version_id],
           nil,
           "followed the stored #{kind_of(state).noun()}"
         ) do
      {:ok, state} ->
        broadcast(state, {:resync, snapshot_of(state)})
        state

      {:error, _reason} ->
        state
    end
  end

  defp mark_diverged(state) do
    info = latest_version(state) || %{by: "someone", at: nil, version_id: nil}

    Draft
    |> Ash.Query.for_read(:by_key, %{kind: state.kind, document_id: state.document_id})
    |> Ash.read_one(system(state))
    |> case do
      {:ok, %Draft{} = draft} ->
        draft
        |> Ash.Changeset.for_update(:mark_diverged, %{
          diverged_at: DateTime.utc_now(),
          diverged_by: info.by
        })
        |> Ash.update(system(state))
        |> case do
          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.error(
              "Editing session #{inspect(state.key)}: diverged not saved: #{inspect(error)}"
            )
        end

      other ->
        Logger.error(
          "Editing session #{inspect(state.key)}: diverged not saved: #{inspect(other)}"
        )
    end

    broadcast(state, {:diverged, info})

    log_activity(
      rechange(%{state | diverged: info}),
      %{"at" => now_iso(), "by" => info.by, "type" => "diverged", "rev" => state.rev},
      :broadcast
    )
  end

  # ── the draft row ───────────────────────────────────────────────────────

  defp update_draft(state, action, args) do
    case read_draft_for_update(state) do
      {:ok, %Draft{} = draft} ->
        draft
        |> Ash.Changeset.for_update(action, args)
        |> Ash.update(system(state))
        |> case do
          {:ok, draft} -> {:ok, draft}
          {:error, error} -> if stale?(error), do: {:error, :stale}, else: {:error, error}
        end

      {:ok, nil} ->
        {:error, :draft_missing}

      error ->
        error
    end
  end

  # The update's compare-and-set is on `rev`, not on the struct, so the
  # struct only has to name the row.
  defp read_draft_for_update(state), do: read_draft(state)

  defp destroy_draft(state) do
    case read_draft(state) do
      {:ok, %Draft{} = draft} ->
        case Ash.destroy(draft, system(state)) do
          :ok ->
            :ok

          {:error, error} ->
            Logger.error(
              "Editing session #{inspect(state.key)}: draft not deleted: #{inspect(error)}"
            )
        end

      _ ->
        :ok
    end
  end

  defp stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  defp stale?(_error), do: false

  # ── participants ─────────────────────────────────────────────────────────────

  defp editor(state, participant_id) do
    case state.participants do
      %{^participant_id => %Participant{mode: :watch}} ->
        {:error, :watching}

      %{^participant_id => participant} ->
        case EditingAccess.edit(state.kind, participant.actor, state.tenant_id) do
          :granted -> {:ok, participant}
          other -> {:error, other}
        end

      _ ->
        {:error, :not_joined}
    end
  end

  # The participant a join takes the place of (`join/3`'s `replaces:`),
  # when the joining process holds it. Told of with the join, once.
  defp drop_replaced(state, participant_id, pid) when is_binary(participant_id) and is_pid(pid) do
    case Map.get(state.participants, participant_id) do
      %Participant{pid: ^pid} = participant ->
        if participant.ref, do: Process.demonitor(participant.ref, [:flush])
        delete_row(state, participant_id)
        %{state | participants: Map.delete(state.participants, participant_id)}

      _other ->
        state
    end
  end

  defp drop_replaced(state, _participant_id, _pid), do: state

  defp drop_participant(state, participant_id) do
    case Map.pop(state.participants, participant_id) do
      {nil, _participants} ->
        state

      {participant, participants} ->
        if participant.ref, do: Process.demonitor(participant.ref, [:flush])
        delete_row(state, participant_id)
        state = %{state | participants: participants}
        broadcast(state, {:presence, participant_list(state)})
        notify_observers(state)
        state
    end
  end

  defp participant_list(state) do
    local =
      state.participants
      |> Map.values()
      |> Enum.sort_by(& &1.joined_at, DateTime)
      |> Enum.map(fn participant ->
        participant
        |> Map.take([:id, :name, :participant_kind, :mode, :focus, :field, :note, :assistant_of])
        |> Map.merge(%{typing: typing_wire(participant.typing), remote: false})
      end)

    local ++ (state.remote |> Map.values() |> Enum.sort_by(& &1.id))
  end

  defp broadcast(state, message) do
    Enum.each(state.participants, fn
      {_id, %Participant{pid: nil}} -> :ok
      {_id, %Participant{quiet: true}} -> :ok
      {_id, participant} -> send(participant.pid, {:editing, state.key, message})
    end)

    if observed?(message), do: notify_observers(state)
    if around_draft?(message), do: notify_observers(state, :editing_observed_presence)
  end

  # The draft of a new document is over: on record first, so that whoever
  # hears of it finds the key closed. Tests keep their own way of ending.
  defp end_new_draft(%{kind: kind} = state, outcome, participant, message)
       when kind in [:pipeline, "pipeline"] do
    info = %{outcome: outcome, by: participant.name, participant_id: participant.id}
    EndedDrafts.put(state.key, info)
    broadcast(state, message)

    Enum.each(state.observers, fn {_ref, pid} ->
      send(pid, {:editing_observed_ended, state.key, info})
    end)
  end

  defp end_new_draft(state, _outcome, _participant, message), do: broadcast(state, message)

  defp notify_observers(state, tag \\ :editing_observed),
    do: Enum.each(state.observers, fn {_ref, pid} -> send(pid, {tag, state.key}) end)

  # What changes the draft an observer draws. A new broadcast that changes
  # it belongs here too, or the flow view (`PipelinesLive.FlowState`) keeps
  # drawing the draft as it was. A divergence leaves the document as it is,
  # but the flow's edit bar says so (its diverged row) and the editor asks
  # about it (`PipelinesLive.Editor.Heading.notices/1`). Who has it open
  # changes on a join and a leave, which tell the observers themselves
  # (`notify_observers/1`); the
  # rest of `:presence` (a focus, typing, another instance's participants) does
  # not change the draft, and goes as `around_draft?/1`.
  defp observed?({:ops, _rev, _ops}), do: true
  defp observed?({tag, _detail}) when tag in [:resync, :committed, :diverged], do: true
  defp observed?(:discarded), do: true
  defp observed?(_other), do: false

  # Who is where and what an agent changed: what the flow's chips and marks
  # read (`FlowState.follow_presence/1`), no reason to draw the draft again.
  defp around_draft?({tag, _detail}) when tag in [:presence, :changes], do: true
  defp around_draft?(_other), do: false

  defp snapshot_of(state) do
    %{
      key: state.key,
      kind: state.kind,
      document_id: state.document_id,
      document: state.document,
      rev: state.rev,
      dirty: state.dirty,
      errors: state.errors,
      activity: state.activity,
      changes: state.changes,
      diverged: state.diverged,
      base: %{updated_at: state.base_updated_at, version_id: state.base_version_id},
      participants: participant_list(state)
    }
  end

  # ── applying, for one operation or many ─────────────────────────────────

  defp do_apply(state, participant, op) do
    started = System.monotonic_time()

    with {:ok, document, applied} <- document_of(state).apply(state.document, op),
         {:ok, state, how, entry} <-
           persist(state, participant, op, document, applied, @persist_attempts) do
      state =
        state
        |> typing(participant.id, op)
        |> remember(how, participant.id)
        |> log_activity(entry, how)
        |> announce(how)
        |> revalidate()

      :telemetry.execute(
        [:alternera, :editing, :op],
        %{duration: System.monotonic_time() - started},
        %{tenant_id: state.tenant_id, kind: state.kind, type: op["type"]}
      )

      {:ok, state}
    else
      {:error, reason} ->
        Logger.warning(
          "Editing session #{inspect(state.key)}: #{inspect(op["type"])} from #{participant.id} refused: #{inspect(reason)}"
        )

        {:error, reason, state}

      {:error, reason, state} ->
        {:error, reason, state}
    end
  end

  # An agent has no page to say where it is: it is where its last applied
  # operation landed, and what it said it was working on is done.
  defp follow_agent(state, participant_id, ops, results) do
    last =
      ops
      |> Enum.zip(results)
      |> Enum.filter(fn {_op, result} -> result == :applied end)
      |> List.last()

    case {last, state.participants} do
      {{op, :applied}, %{^participant_id => %Participant{pid: nil} = participant}} ->
        {node, field} = Fields.place(op)
        participant = %{participant | focus: node, field: field, note: nil}
        state = %{state | participants: Map.put(state.participants, participant_id, participant)}
        broadcast(state, {:presence, participant_list(state)})
        state

      _ ->
        state
    end
  end

  # The history `changes_since/3` answers from. A resync means operations
  # this session never saw, so the history starts over.
  defp remember(state, {:ops, ops}, participant_id) do
    entries = Enum.map(ops, &Map.put(&1, :participant_id, participant_id))
    %{state | history: Enum.take(Enum.reverse(entries) ++ state.history, state.ops_history)}
  end

  defp remember(state, :resync, _participant_id),
    do: %{state | history: [], history_from: state.rev}

  # The oldest revision the history can answer from: where it started, or,
  # once full, just before the oldest operation it still holds.
  defp history_floor(state) do
    case {length(state.history) >= state.ops_history, List.last(state.history)} do
      {true, %{rev: rev}} -> max(state.history_from, rev - 1)
      _ -> state.history_from
    end
  end

  defp others_since(state, participant_id, base_rev) do
    if base_rev >= history_floor(state) or base_rev >= state.rev do
      others =
        state.history
        |> Enum.filter(&(&1.rev > base_rev and &1.participant_id != participant_id))
        |> Enum.reverse()
        |> Enum.map(&Map.delete(&1, :participant_id))

      %{others: others}
    else
      %{others: nil, snapshot: snapshot_of(state)}
    end
  end

  defp not_too_many(state, participant_id, ops) do
    if length(ops) <= @max_ops_per_call do
      :ok
    else
      Logger.warning(
        "Editing session #{inspect(state.key)}: #{length(ops)} operations from #{participant_id} refused: too many"
      )

      {:error, :too_many}
    end
  end

  # A lease participant's call renews its lease and counts against its rate;
  # a process participant's passes untouched.
  defp leased(state, participant_id) do
    case state.participants do
      %{^participant_id => %Participant{lease_until: until} = participant}
      when is_integer(until) ->
        now = now_ms()
        calls = Enum.filter(participant.calls, &(now - &1 < 1_000))

        if length(calls) >= state.rate_per_s do
          Logger.warning(
            "Editing session #{inspect(state.key)}: #{participant_id} refused: more than #{state.rate_per_s} calls a second"
          )

          {:error, :rate_limited}
        else
          participant = %{participant | calls: [now | calls], lease_until: now + state.lease_ms}
          {:ok, put_in(state.participants[participant_id], participant)}
        end

      _ ->
        {:ok, state}
    end
  end

  # ── where everyone is ───────────────────────────────────────────────────

  # A change to a field marks its participant as typing in it for `typing_ms`;
  # each further change renews it (an older timer finds its ref replaced).
  defp typing(state, participant_id, op) do
    case {Fields.keys_of(op), state.participants} do
      {[key | _], %{^participant_id => participant}} ->
        ref = make_ref()
        Process.send_after(self(), {:typing_done, participant_id, ref}, state.typing_ms)

        state =
          put_in(state.participants[participant_id], %{participant | typing: key, typing_ref: ref})

        if participant.typing != key, do: broadcast(state, {:presence, participant_list(state)})
        state

      _ ->
        state
    end
  end

  defp typing_wire({node, field}), do: %{node: node, field: field}
  defp typing_wire(nil), do: nil

  # ── the licence ─────────────────────────────────────────────────────────

  # Whether the actor may join (`handle_call({:join, …})`): edit or watch
  # by its rights, and an editor within the cap on editing users.
  defp join_access(state, mode, actor) do
    access =
      case mode do
        :edit -> EditingAccess.edit(state.kind, actor, state.tenant_id)
        :watch -> EditingAccess.watch(actor, state.tenant_id)
      end

    if access == :granted and mode == :edit, do: editor_cap(state, actor), else: access
  end

  # Without the gate, one editing user: the same user may edit from a
  # second tab, anyone else watches. Editors of other instances count by
  # their rows, read now rather than at the last beat.
  defp editor_cap(state, actor) do
    if Licensing.feature_enabled?(:collaborative_editing) or ApiKey.from_actor(actor) do
      :granted
    else
      me = actor_id(actor)

      local =
        for {_id, %Participant{mode: :edit, participant_kind: :user} = participant} <-
              state.participants,
            actor_id(participant.actor) != me,
            do: participant.name

      remote =
        for row <- read_rows(state),
            row.mode == :edit,
            row.participant_kind != :agent,
            row.instance_id != InstanceIdentity.id(),
            do: row.name

      case Enum.uniq(local ++ remote) do
        [] -> :granted
        names -> {:editor_cap, names}
      end
    end
  end

  # ── activity ────────────────────────────────────────────────────────────

  # `:resync` leaves the telling to the snapshot that follows.
  defp log_activity(state, entry, how) do
    state = %{
      state
      | activity: Enum.take(state.activity ++ [entry], -@activity_cap),
        log: Enum.take(state.log ++ [entry], -Draft.log_cap())
    }

    if how != :resync, do: broadcast(state, {:activity, [entry]})
    state
  end

  # ── other instances ─────────────────────────────────────────────────────

  defp beat(%{participants: participants} = state) when participants == %{}, do: state

  defp beat(state) do
    now = now_ms()

    state =
      state.participants
      |> Enum.filter(fn {_id, participant} ->
        participant.lease_until && participant.lease_until < now
      end)
      |> Enum.reduce(state, fn {participant_id, _participant}, state ->
        Logger.info("Editing session #{inspect(state.key)}: lease of #{participant_id} ran out")
        drop_participant(state, participant_id)
      end)

    Enum.each(state.participants, fn {_id, participant} -> upsert_row(state, participant) end)
    sweep_rows(state)
    me = InstanceIdentity.id()

    remote =
      for row <- read_rows(state),
          row.instance_id != me,
          not Map.has_key?(state.participants, row.participant_id),
          into: %{} do
        {row.participant_id,
         %{
           id: row.participant_id,
           name: row.name,
           participant_kind: row.participant_kind,
           mode: row.mode,
           focus: row.focus,
           field: nil,
           typing: nil,
           remote: true
         }}
      end

    state =
      if remote != state.remote do
        state = %{state | remote: remote}
        broadcast(state, {:presence, participant_list(state)})
        state
      else
        state
      end

    schedule_poll(state)
  end

  defp schedule_poll(%{remote: remote, poll_timer: nil} = state) when remote != %{},
    do: %{state | poll_timer: Process.send_after(self(), :poll, state.poll_ms)}

  defp schedule_poll(state), do: state

  # Another instance's session wrote the draft: take its copy.
  defp poll(%{remote: remote} = state) when remote == %{}, do: state

  defp poll(state) do
    state =
      case read_draft(state) do
        {:ok, %Draft{rev: rev} = draft} when rev > state.rev ->
          :telemetry.execute([:alternera, :editing, :resync], %{count: 1}, %{
            tenant_id: state.tenant_id
          })

          state =
            state
            |> from_draft(draft)
            |> log_activity(
              %{"at" => now_iso(), "by" => nil, "type" => "resynced", "rev" => draft.rev},
              :resync
            )
            |> revalidate()

          broadcast(state, {:resync, snapshot_of(state)})
          state

        _ ->
          state
      end

    schedule_poll(state)
  end

  defp upsert_row(state, participant) do
    ParticipantRow
    |> Ash.Changeset.for_create(
      :upsert,
      %{
        tenant_id: state.tenant_id,
        kind: state.kind,
        document_id: state.document_id,
        participant_id: participant.id,
        instance_id: InstanceIdentity.id(),
        name: participant.name,
        participant_kind: participant.participant_kind,
        mode: participant.mode,
        focus: participant.focus,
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
          "Editing session #{inspect(state.key)}: participant row of #{participant.id} not written: #{inspect(error)}"
        )
    end
  end

  defp read_rows(state) do
    ParticipantRow
    |> Ash.Query.for_read(
      :for_draft,
      %{kind: state.kind, document_id: state.document_id},
      system(state)
    )
    |> Ash.read()
    |> case do
      {:ok, rows} ->
        rows

      {:error, error} ->
        Logger.error(
          "Editing session #{inspect(state.key)}: participant rows not read: #{inspect(error)}"
        )

        []
    end
  end

  defp sweep_rows(state) do
    ParticipantRow
    |> Ash.Query.for_read(:stale, %{}, system(state))
    |> Ash.read()
    |> case do
      {:ok, rows} ->
        Enum.each(rows, &destroy_row(state, &1))

      {:error, error} ->
        Logger.error(
          "Editing session #{inspect(state.key)}: stale participant rows not read: #{inspect(error)}"
        )
    end
  end

  # A participant's row goes when it leaves. A session that dies leaves its rows
  # behind; the 90-second rule ignores them and a later sweep deletes them.
  # A leave can come after the database is gone (a test's sandbox, a
  # shutdown), so a failure here is only a warning.
  defp delete_row(state, participant_id) do
    ParticipantRow
    |> Ash.Query.filter(
      kind == ^state.kind and document_id == ^state.document_id and
        participant_id == ^participant_id
    )
    |> Ash.read(system(state))
    |> case do
      {:ok, rows} ->
        Enum.each(rows, &destroy_row(state, &1))

      {:error, error} ->
        Logger.warning(
          "Editing session #{inspect(state.key)}: participant row of #{participant_id} not read: #{inspect(error)}"
        )
    end
  rescue
    error ->
      Logger.warning(
        "Editing session #{inspect(state.key)}: participant row of #{participant_id} not deleted: " <>
          Exception.message(error)
      )
  catch
    # The connection's owner went away mid-query: the pool exits the caller.
    :exit, reason ->
      Logger.warning(
        "Editing session #{inspect(state.key)}: participant row of #{participant_id} not deleted: " <>
          inspect(reason)
      )
  end

  defp destroy_row(state, row) do
    case Ash.destroy(row, system(state)) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.warning(
          "Editing session #{inspect(state.key)}: participant row #{row.participant_id} not deleted: #{inspect(error)}"
        )
    end
  end

  defp schedule_idle(%{participants: participants, holders: holders} = state)
       when participants == %{} and holders == %{} do
    state = cancel_idle(state)
    %{state | idle_timer: Process.send_after(self(), :idle_stop, state.idle_ms)}
  end

  defp schedule_idle(state), do: state

  defp cancel_idle(%{idle_timer: nil} = state), do: state

  defp cancel_idle(state) do
    Process.cancel_timer(state.idle_timer)
    %{state | idle_timer: nil}
  end

  # ── helpers ─────────────────────────────────────────────────────────────

  defp kind_of(state), do: Kind.module(state.kind)
  defp document_of(state), do: kind_of(state).document()

  # What a save returns and broadcasts. `pipeline_id` / `test_id` /
  # `api_definition_id` / `request_draft_id` name the saved document for the
  # participants that read it by its kind's name;
  # `warnings` are the save's own (a pipeline's validations put them on the
  # record's metadata, `Pipelines.Changes.ValidateDeclarations`), for the
  # editor to show.
  defp saved_info(state, record, version_id, created?, participant) do
    %{
      document_id: record.id,
      version_id: version_id,
      created: created?,
      warnings: Map.get(record.__metadata__ || %{}, :warnings, []),
      by: participant.name,
      at: now_iso()
    }
    |> Map.put(String.to_existing_atom("#{state.kind}_id"), record.id)
  end

  defp new_document?(%{document_id: "new:" <> _}), do: true
  defp new_document?(_state), do: false

  # The id of the stored record the session edits; nil before its first save.
  defp stored_id(%{document_id: "new:" <> _}), do: nil
  defp stored_id(%{document_id: id}), do: to_string(id)

  defp latest_version(%{document_id: "new:" <> _}), do: nil

  defp latest_version(state) do
    case kind_of(state).version_resource() do
      nil -> last_save(state)
      versions -> latest_version(state, versions)
    end
  end

  # A kind without versions: the stored record says who saved it last.
  defp last_save(state) do
    case read_stored(state) do
      {:ok, %{} = stored} -> Kernel.apply(kind_of(state), :last_save, [stored])
      # Gone, or not read (logged there).
      _none -> nil
    end
  end

  defp latest_version(state, versions) do
    versions
    |> Ash.Query.filter(version_source_id == ^state.document_id)
    |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.load(:user)
    |> Ash.read(authorize?: false, tenant: state.tenant_id)
    |> case do
      {:ok, [version]} ->
        %{
          version_id: version.id,
          at: version.version_inserted_at,
          by: saved_by(version),
          by_user_id: saved_by_user(version)
        }

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.error(
          "Editing session #{inspect(state.key)}: versions not read: #{inspect(error)}"
        )

        nil
    end
  end

  # A save made with an API key (an agent's `update_pipeline`) names the
  # key, as a session participant of that key is named; others name the user.
  defp saved_by(%{api_key_name: name}) when is_binary(name) and name != "", do: name
  defp saved_by(%{user: %{} = user}), do: display_name(user)
  defp saved_by(_version), do: "someone"

  # The user who saved, so that each viewer can tell their own save made
  # on another page ("You saved…"); none for a save made with an API key,
  # which is the key's, not its owner's own hand.
  defp saved_by_user(%{api_key_name: name}) when is_binary(name) and name != "", do: nil
  defp saved_by_user(%{user_id: id}) when is_binary(id), do: id
  defp saved_by_user(_version), do: nil

  defp assistant_of(actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) -> actor_id(actor)
      _ -> nil
    end
  end

  # The assistant's conversation key (spec 057) is named after its
  # conversation id; the editor shows whose assistant it is instead.
  @doc """
  The name `actor` goes by in a session's activity: an assistant's for its
  person, an API key's own, else the person's.
  """
  @spec display_name(term()) :: String.t()
  def display_name(actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) ->
        "Assistant for " <> person_name(actor)

      %{name: name} when is_binary(name) and name != "" ->
        name

      _ ->
        person_name(actor)
    end
  end

  defp person_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp person_name(%{email: email} = user) when not is_nil(email), do: MemberName.shown(user)
  defp person_name(_actor), do: "someone"

  defp actor_id(%{id: id}), do: id
  defp actor_id(_actor), do: nil

  # The participant a join adds (`handle_call({:join, …})`): an agent's lease,
  # renewed when it holds one, or a LiveView, monitored.
  defp join_participant(state, opts, actor) do
    if Keyword.get(opts, :lease, false) do
      case lease_of(state, actor) do
        # Its place, not what it was doing: a note or a focus from
        # before would tell the others it is still working there.
        %Participant{} = held ->
          %{
            held
            | lease_until: now_ms() + state.lease_ms,
              focus: nil,
              field: nil,
              note: nil,
              typing: nil
          }

        nil ->
          %Participant{
            id: "mcp:" <> Ecto.UUID.generate(),
            lease_until: now_ms() + state.lease_ms
          }
      end
    else
      pid = Keyword.fetch!(opts, :pid)

      %Participant{
        id: "lv:" <> Ecto.UUID.generate(),
        pid: pid,
        ref: Process.monitor(pid),
        quiet: Keyword.get(opts, :quiet, false)
      }
    end
  end

  # The lease participant `actor` already holds, which a join of theirs takes
  # again (renewed, in the mode now asked for) in place of a second chip:
  # an agent that lost its token, or joins anew each turn, stays one
  # participant. Held by the same assistant conversation (one conversation
  # is one agent, whichever key it holds now: a key can be re-minted), else
  # by the same user with the same API key (`identity/1`). Another
  # conversation, or another key, is another agent and joins on its own.
  defp lease_of(state, actor) do
    case lease_identity(actor) do
      :nobody ->
        nil

      who ->
        Enum.find_value(state.participants, fn
          {"mcp:" <> _, %Participant{actor: held} = participant} ->
            if lease_identity(held) == who, do: participant

          _other ->
            nil
        end)
    end
  end

  defp lease_identity(actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) ->
        if actor_id(actor), do: {:conversation, actor_id(actor), id}, else: :nobody

      _key ->
        identity(actor)
    end
  end

  # Who an actor is, for `held_by?/3` and `participant_of/2`: its user and the key it came with.
  # An actor without a user id is nobody, and nobody holds a participant.
  defp identity(actor) do
    case actor_id(actor) do
      nil ->
        :nobody

      id ->
        key = ApiKey.from_actor(actor)
        {id, key && Map.get(key, :id)}
    end
  end

  defp same_time?(nil, nil), do: true
  defp same_time?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_time?(_a, _b), do: false

  defp now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp now_ms, do: System.monotonic_time(:millisecond)

  defp system(state), do: [actor: SystemActor.new(), tenant: state.tenant_id]
end
