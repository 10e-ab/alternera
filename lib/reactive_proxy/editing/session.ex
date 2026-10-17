defmodule ReactiveProxy.Editing.Session do
  @moduledoc """
  The editing session of one document: the one place its working copy
  lives while it is open, shared by every client editing or watching it.

  One process per key `{tenant_id, kind, document_id}`
  (`Editing.Sessions`), registered in `ReactiveProxy.Editing.SessionRegistry`
  and started under `Editing.SessionSupervisor`. A client joins with its
  pid and gets a snapshot; the session monitors the pid and sends it every
  change as `{:editing, key, message}`:

    * `{:ops, rev, [%{op:, by:, at:, rev:}]}` — operations applied, in
      order; a client applies `op` to its copy with `Editing.Document.apply/2`;
    * `{:resync, snapshot}` — replace the copy (after a save, *Take
      theirs*, or a write that lost the race to another instance);
    * `{:errors, errors}` — the save check's errors, by node id or field;
    * `{:diverged, info}` — the stored document changed outside the
      session (`info`: `by`, `at`, `version_id`);
    * `{:committed, info}` — the document was saved;
    * `{:presence, clients}`;
    * `:discarded` — the draft is gone (discarded, or its document
      deleted); the session stops.

  ## The draft row

  Every applied operation is written to the document's
  `Editing.Draft` before it is broadcast, with a compare-and-set on the
  row's `rev`. The row is what survives a restart, and the compare-and-set
  is what keeps two instances apart without a cluster: a session whose
  write finds the row moved (`Ash.Error.Changes.StaleRecord`) reloads it,
  applies the operation again on the fresh copy, and resyncs its clients.
  `rev` only increases; a save and *Take theirs* advance it too.

  ## Saving

  `commit/3` runs the pipeline's own `:update` (or `:create`) action as
  the saving user, so every check, cache clear and version of a save
  happens as before. It is refused while the stored pipeline has moved
  since the draft started (`base_updated_at`), until a client chooses
  *Take theirs* or *Overwrite* (`resolve_divergence/3`). The session
  hears of outside writes on `"pipelines:<tenant_id>"`
  (`Pipelines.Changes.ClearCacheAfterChange`); a draft without unsaved
  edits simply follows the stored document.

  The session stops `idle_ms` (default ten minutes, `:editing_idle_ms` in
  the application environment) after its last client left. The draft row
  stays.
  """

  use GenServer, restart: :transient

  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.ApiKey
  alias ReactiveProxy.Editing.Access, as: EditingAccess
  alias ReactiveProxy.Editing.Document
  alias ReactiveProxy.Editing.Draft
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Validation
  alias ReactiveProxy.SystemActor

  @call_timeout 15_000
  @default_idle_ms :timer.minutes(10)
  @persist_attempts 3

  defmodule Client do
    @moduledoc false
    defstruct [:id, :pid, :ref, :actor, :name, :client_kind, :mode, :focus, :joined_at]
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
    :diverged,
    :idle_ms,
    :idle_timer,
    seed: %{},
    errors: %{},
    clients: %{}
  ]

  # ── API ─────────────────────────────────────────────────────────────────

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Joins `pid` (default the caller) as `actor`. `mode` is `:edit`
  (default) or `:watch`. Returns the client id and a snapshot.
  """
  @spec join(pid(), term(), keyword()) ::
          {:ok, String.t(), map()} | {:error, :denied | :unknown}
  def join(session, actor, opts \\ []) do
    GenServer.call(session, {:join, Keyword.put_new(opts, :pid, self()), actor}, @call_timeout)
  end

  @doc "Applies an operation (`Editing.Document`). Returns the new revision."
  @spec apply(pid(), String.t(), map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def apply(session, client_id, op),
    do: GenServer.call(session, {:apply, client_id, op}, @call_timeout)

  @doc "Where the client is: a node id, `node:field`, or nil."
  @spec focus(pid(), String.t(), String.t() | nil) :: :ok
  def focus(session, client_id, target), do: GenServer.cast(session, {:focus, client_id, target})

  @doc """
  Saves the working copy. `close: true` also leaves. Returns
  `{:ok, %{version_id, pipeline_id, created}}`, or
  `{:error, {:base_moved, info}}`, or the action's error.
  """
  @spec commit(pid(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def commit(session, client_id, opts \\ []),
    do: GenServer.call(session, {:commit, client_id, opts}, @call_timeout)

  @doc "After an outside change: `:take_theirs` (reload, edits lost) or `:overwrite` (save anyway)."
  @spec resolve_divergence(pid(), String.t(), :take_theirs | :overwrite) ::
          {:ok, map()} | {:error, term()}
  def resolve_divergence(session, client_id, choice) when choice in [:take_theirs, :overwrite],
    do: GenServer.call(session, {:resolve, client_id, choice}, @call_timeout)

  @doc "Drops the unsaved edits: the copy goes back to the stored document (a new one is deleted)."
  @spec discard(pid(), String.t()) :: :ok | {:error, term()}
  def discard(session, client_id),
    do: GenServer.call(session, {:discard, client_id}, @call_timeout)

  @doc "Leaves the session."
  @spec leave(pid(), String.t()) :: :ok
  def leave(session, client_id), do: GenServer.call(session, {:leave, client_id}, @call_timeout)

  @doc "The session's current state, as a join returns it."
  @spec snapshot(pid()) :: map()
  def snapshot(session), do: GenServer.call(session, :snapshot, @call_timeout)

  # ── lifecycle ───────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    {tenant_id, kind, document_id} = key = Keyword.fetch!(opts, :key)
    Process.put(:"$callers", Keyword.get(opts, :callers, []))
    Enum.each(Keyword.get(opts, :pdict, []), fn {k, v} -> Process.put(k, v) end)

    state = %__MODULE__{
      key: key,
      seed: Keyword.get(opts, :seed, %{}),
      tenant_id: tenant_id,
      kind: kind,
      document_id: document_id,
      idle_ms:
        Keyword.get_lazy(opts, :idle_ms, fn ->
          Application.get_env(:reactive_proxy, :editing_idle_ms, @default_idle_ms)
        end)
    }

    case load(state) do
      {:ok, state} ->
        Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "pipelines:#{tenant_id}")
        {:ok, schedule_idle(state)}

      {:error, reason} ->
        Logger.error("Editing session #{inspect(key)} could not load: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:join, opts, actor}, _from, state) do
    mode = Keyword.get(opts, :mode, :edit)

    access =
      case mode do
        :edit -> EditingAccess.edit(state.kind, actor, state.tenant_id)
        :watch -> EditingAccess.watch(actor, state.tenant_id)
      end

    if access == :granted do
      pid = Keyword.fetch!(opts, :pid)

      client = %Client{
        id: "lv:" <> Ecto.UUID.generate(),
        pid: pid,
        ref: Process.monitor(pid),
        actor: actor,
        name: display_name(actor),
        client_kind: if(ApiKey.from_actor(actor), do: :agent, else: :user),
        mode: mode,
        joined_at: DateTime.utc_now()
      }

      state = cancel_idle(%{state | clients: Map.put(state.clients, client.id, client)})
      broadcast(state, {:presence, client_list(state)})
      {:reply, {:ok, client.id, snapshot_of(state)}, state}
    else
      Logger.warning(
        "Editing session #{inspect(state.key)}: #{mode} refused for #{inspect(actor_id(actor))} (#{access})"
      )

      {:reply, {:error, access}, state}
    end
  end

  def handle_call({:apply, client_id, op}, _from, state) do
    started = System.monotonic_time()

    with {:ok, client} <- editor(state, client_id),
         {:ok, document, applied} <- Document.apply(state.document, op),
         {:ok, state, how} <- persist(state, client, op, document, applied, @persist_attempts) do
      state = state |> announce(how) |> revalidate()

      :telemetry.execute(
        [:reactive_proxy, :editing, :op],
        %{duration: System.monotonic_time() - started},
        %{tenant_id: state.tenant_id, kind: state.kind, type: op["type"]}
      )

      {:reply, {:ok, state.rev}, state}
    else
      {:error, reason} ->
        Logger.warning(
          "Editing session #{inspect(state.key)}: #{inspect(op["type"])} from #{client_id} refused: #{inspect(reason)}"
        )

        {:reply, {:error, reason}, state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:commit, client_id, opts}, _from, state) do
    case editor(state, client_id) do
      {:ok, client} -> commit_as(state, client, client_id, opts)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:resolve, client_id, :overwrite}, from, state),
    do: handle_call({:commit, client_id, [force: true]}, from, state)

  def handle_call({:resolve, client_id, :take_theirs}, _from, state) do
    with {:ok, _client} <- editor(state, client_id),
         {:ok, state} <- take_stored(state, "take theirs") do
      {:reply, {:ok, snapshot_of(state)}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:discard, client_id}, _from, state) do
    case editor(state, client_id) do
      {:ok, _client} -> discard_draft(state)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:leave, client_id}, _from, state) do
    state = drop_client(state, client_id)
    {:reply, :ok, schedule_idle(state)}
  end

  def handle_call(:snapshot, _from, state), do: {:reply, snapshot_of(state), state}

  @impl true
  def handle_cast({:focus, client_id, target}, state) do
    case state.clients do
      %{^client_id => client} ->
        state = %{state | clients: Map.put(state.clients, client_id, %{client | focus: target})}
        broadcast(state, {:presence, client_list(state)})
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.clients, fn {_id, client} -> client.ref == ref end) do
      {client_id, _client} -> {:noreply, state |> drop_client(client_id) |> schedule_idle()}
      nil -> {:noreply, state}
    end
  end

  # A pipeline never saved has no way back to its draft once its last
  # editor is gone (its key is random), so the draft goes with the session.
  def handle_info(:idle_stop, state) do
    cond do
      state.clients != %{} ->
        {:noreply, state}

      new_document?(state) ->
        destroy_draft(state)
        {:stop, :normal, state}

      true ->
        {:stop, :normal, state}
    end
  end

  def handle_info(
        {:pipeline_changed, tenant_id},
        %{tenant_id: tenant_id, kind: :pipeline} = state
      ) do
    {:noreply, follow_stored(state)}
  end

  def handle_info(
        {:pipelines_deleted, tenant_id},
        %{tenant_id: tenant_id, kind: :pipeline} = state
      ) do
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

  def handle_info(_message, state), do: {:noreply, state}

  defp commit_as(state, client, client_id, opts) do
    case save(state, client, Keyword.get(opts, :force, false)) do
      {:ok, info, state} ->
        state =
          if Keyword.get(opts, :close, false), do: drop_client(state, client_id), else: state

        if info.created,
          do: {:stop, :normal, {:ok, info}, state},
          else: {:reply, {:ok, info}, schedule_idle(state)}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp discard_draft(state) do
    if new_document?(state) do
      destroy_draft(state)
      broadcast(state, :discarded)
      {:stop, :normal, :ok, state}
    else
      case take_stored(state, "discard") do
        {:ok, state} -> {:reply, :ok, state}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    end
  end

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
      | document: draft.document,
        rev: draft.rev,
        dirty: draft.dirty,
        base_updated_at: draft.base_updated_at,
        base_version_id: draft.base_version_id,
        diverged:
          draft.diverged_at &&
            %{by: draft.diverged_by, at: draft.diverged_at, version_id: nil}
    }
  end

  # A draft found at load whose stored document moved while no session ran.
  defp check_base(state, nil), do: state

  defp check_base(state, stored) do
    cond do
      same_time?(stored.updated_at, state.base_updated_at) -> state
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
          {Document.new(state.seed), nil, nil}

        stored ->
          {Document.from_stored(stored), stored.updated_at, latest_version(state)[:version_id]}
      end

    Draft
    |> Ash.Changeset.for_create(:start, %{
      tenant_id: state.tenant_id,
      kind: state.kind,
      document_id: state.document_id,
      document: document,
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

  defp read_stored(%{kind: :pipeline} = state) do
    case Ash.get(
           Pipeline,
           state.document_id,
           Keyword.put(system(state), :not_found_error?, false)
         ) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        Logger.error(
          "Editing session #{inspect(state.key)}: pipeline not read: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # ── applying ────────────────────────────────────────────────────────────

  # Writes the operation to the draft row. A row another instance moved is
  # reloaded and the operation applied again on it.
  defp persist(state, client, op, document, applied, attempts) do
    rev = state.rev + 1

    case update_draft(state, :apply_op, %{
           base_rev: state.rev,
           document: document,
           entry: entry(client, applied, rev),
           last_editor: client.name
         }) do
      {:ok, _draft} ->
        {:ok, %{state | document: document, rev: rev, dirty: true},
         {:ops, [%{op: applied, by: client.name, at: now_iso(), rev: rev}]}}

      {:error, :stale} when attempts > 1 ->
        :telemetry.execute([:reactive_proxy, :editing, :resync], %{count: 1}, %{
          tenant_id: state.tenant_id
        })

        case read_draft(state) do
          {:ok, %Draft{} = draft} -> reapply(from_draft(state, draft), client, op, attempts - 1)
          {:ok, nil} -> {:error, :draft_missing}
          {:error, _error} -> {:error, :not_saved}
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
  defp reapply(state, client, op, attempts) do
    case Document.apply(state.document, op) do
      {:ok, document, applied} ->
        case persist(state, client, op, document, applied, attempts) do
          {:ok, state, _how} -> {:ok, state, :resync}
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

  defp entry(client, op, rev) do
    # What and where, never a value: settings can hold secrets.
    %{
      "at" => now_iso(),
      "by" => client.name,
      "client_kind" => Atom.to_string(client.client_kind),
      "type" => op["type"],
      "target" => op["id"] || op["list"] || op["owner"] || op["key"],
      "field" => op["field"],
      "rev" => rev
    }
  end

  # The save check, as the editor shows it: messages by node id, else by
  # field.
  defp revalidate(%{kind: :pipeline} = state) do
    errors =
      try do
        state.document
        |> Document.to_stored()
        |> Validation.validate(tenant_id: state.tenant_id, pipeline: state.stored)
        |> Map.fetch!(:errors)
        |> Enum.group_by(&(&1.node || &1.field || "pipeline"), & &1.message)
      rescue
        error ->
          Logger.error(
            "Editing session #{inspect(state.key)}: validation raised: " <>
              Exception.format(:error, error, __STACKTRACE__)
          )

          state.errors
      end

    if errors != state.errors, do: broadcast(state, {:errors, errors})
    %{state | errors: errors}
  end

  # ── saving ──────────────────────────────────────────────────────────────

  defp save(state, client, force?) do
    if new_document?(state), do: create(state, client), else: update(state, client, force?)
  end

  defp create(state, client) do
    attrs = state.document |> Document.to_stored() |> Map.put(:tenant_id, state.tenant_id)

    Pipeline
    |> Ash.Changeset.for_create(:create, attrs, actor: client.actor)
    |> Ash.create()
    |> case do
      {:ok, pipeline} ->
        destroy_draft(state)

        info = %{
          pipeline_id: pipeline.id,
          version_id: nil,
          created: true,
          by: client.name,
          at: now_iso()
        }

        broadcast(state, {:committed, info})
        {:ok, info, state}

      {:error, error} ->
        Logger.warning("Editing session #{inspect(state.key)}: create refused: #{inspect(error)}")
        {:error, error, state}
    end
  end

  defp update(state, client, force?) do
    with {:ok, %Pipeline{} = current} <- read_stored(state),
         :ok <- base_unchanged(state, current, force?) do
      attrs =
        state.document
        |> Document.to_stored()
        |> Map.put(:expected_updated_at, current.updated_at)

      current
      |> Ash.Changeset.for_update(:update, attrs, actor: client.actor)
      |> Ash.update()
      |> case do
        {:ok, updated} ->
          state = %{state | stored: updated}
          version_id = latest_version(state)[:version_id]

          case rebase(state, updated, version_id, client.name, "save") do
            {:ok, state} ->
              info = %{
                pipeline_id: updated.id,
                version_id: version_id,
                created: false,
                by: client.name,
                at: now_iso()
              }

              broadcast(state, {:committed, info})
              broadcast(state, {:resync, snapshot_of(state)})
              {:ok, info, state}

            {:error, reason} ->
              {:error, reason, state}
          end

        {:error, error} ->
          if stale_pipeline?(error) do
            # Written in between the check above and the update.
            Logger.warning(
              "Editing session #{inspect(state.key)}: save refused, the pipeline moved"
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
        Logger.warning("Editing session #{inspect(state.key)}: save refused, the pipeline moved")
        {:error, {:base_moved, info}, mark_diverged(state)}

      {:error, error} ->
        {:error, error, state}
    end
  end

  defp base_unchanged(_state, _current, true), do: :ok

  defp base_unchanged(state, current, false) do
    if same_time?(current.updated_at, state.base_updated_at),
      do: :ok,
      else:
        {:error,
         {:base_moved, latest_version(state) || %{by: "someone", at: nil, version_id: nil}}}
  end

  defp take_stored(state, why) do
    case read_stored(state) do
      {:ok, %Pipeline{} = stored} ->
        state = %{state | stored: stored}

        with {:ok, state} <-
               rebase(state, stored, latest_version(state)[:version_id], nil, why) do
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
    document = Document.from_stored(stored)

    case update_draft(state, :rebase, %{
           base_rev: state.rev,
           document: document,
           base_updated_at: stored.updated_at,
           base_version_id: version_id,
           entry: %{"at" => now_iso(), "by" => by, "type" => why, "rev" => state.rev + 1},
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
            diverged: nil
        }

        {:ok, revalidate(state)}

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
        {:ok, %Pipeline{} = stored} ->
          cond do
            same_time?(stored.updated_at, state.base_updated_at) -> state
            state.dirty and state.diverged == nil -> mark_diverged(%{state | stored: stored})
            state.dirty -> %{state | stored: stored}
            true -> rebase_quietly(state, stored)
          end

        _ ->
          state
      end
    end
  end

  defp rebase_quietly(state, stored) do
    state = %{state | stored: stored}

    case rebase(
           state,
           stored,
           latest_version(state)[:version_id],
           nil,
           "followed the stored pipeline"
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
    %{state | diverged: info}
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

  defp stale_pipeline?(%ReactiveProxy.Pipelines.Errors.StalePipeline{}), do: true

  defp stale_pipeline?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &stale_pipeline?/1)

  defp stale_pipeline?(_error), do: false

  defp stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  defp stale?(_error), do: false

  # ── clients ─────────────────────────────────────────────────────────────

  defp editor(state, client_id) do
    case state.clients do
      %{^client_id => %Client{mode: :watch}} ->
        {:error, :watching}

      %{^client_id => client} ->
        case EditingAccess.edit(state.kind, client.actor, state.tenant_id) do
          :granted -> {:ok, client}
          other -> {:error, other}
        end

      _ ->
        {:error, :not_joined}
    end
  end

  defp drop_client(state, client_id) do
    case Map.pop(state.clients, client_id) do
      {nil, _clients} ->
        state

      {client, clients} ->
        Process.demonitor(client.ref, [:flush])
        state = %{state | clients: clients}
        broadcast(state, {:presence, client_list(state)})
        state
    end
  end

  defp client_list(state) do
    state.clients
    |> Map.values()
    |> Enum.sort_by(& &1.joined_at, DateTime)
    |> Enum.map(&Map.take(&1, [:id, :name, :client_kind, :mode, :focus]))
  end

  defp broadcast(state, message) do
    Enum.each(state.clients, fn {_id, client} ->
      send(client.pid, {:editing, state.key, message})
    end)
  end

  defp snapshot_of(state) do
    %{
      key: state.key,
      kind: state.kind,
      document_id: state.document_id,
      document: state.document,
      rev: state.rev,
      dirty: state.dirty,
      errors: state.errors,
      diverged: state.diverged,
      base: %{updated_at: state.base_updated_at, version_id: state.base_version_id},
      clients: client_list(state)
    }
  end

  defp schedule_idle(%{clients: clients} = state) when clients == %{} do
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

  defp new_document?(%{document_id: "new:" <> _}), do: true
  defp new_document?(_state), do: false

  defp latest_version(%{document_id: "new:" <> _}), do: nil

  defp latest_version(state) do
    Pipeline.Version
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
          by: (version.user && display_name(version.user)) || "someone"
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

  defp display_name(actor) do
    case ApiKey.from_actor(actor) do
      %{name: name} when is_binary(name) and name != "" ->
        name

      _ ->
        case actor do
          %{name: name} when is_binary(name) and name != "" -> name
          %{email: email} when not is_nil(email) -> to_string(email)
          _ -> "someone"
        end
    end
  end

  defp actor_id(%{id: id}), do: id
  defp actor_id(_actor), do: nil

  defp same_time?(nil, nil), do: true
  defp same_time?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_time?(_a, _b), do: false

  defp now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp system(state), do: [actor: SystemActor.new(), tenant: state.tenant_id]
end
