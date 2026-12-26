defmodule Alternera.Editing.Sessions do
  @moduledoc """
  Finds or starts the editing session of a document (`Editing.Session`).

  A key is `{tenant_id, kind, document_id}`: `kind` is `:pipeline` (tests
  follow), `document_id` the row id, or `"new:" <> uuid` for a document
  not saved yet. At most one session per key runs on an instance; the
  registry decides a race between two openers and both get the winner.
  """

  require Ash.Query
  require Logger

  alias Alternera.Editing.DraftDiff
  alias Alternera.Editing.EndedDrafts
  alias Alternera.Editing.Rejoin
  alias Alternera.Editing.Session
  alias Alternera.Editing.SessionCrashes
  alias Alternera.Editing.SessionSupervisor
  alias Alternera.Pipelines.LoopOrphans

  @registry Alternera.Editing.SessionRegistry

  @type key :: {String.t(), :pipeline | :test, String.t()}

  @doc "The key of a document."
  @spec key(String.t(), :pipeline | :test, String.t()) :: key()
  def key(tenant_id, kind, document_id), do: {tenant_id, kind, document_id}

  @doc "A key for a document not saved yet."
  @spec new_key(String.t(), :pipeline | :test) :: key()
  def new_key(tenant_id, kind), do: {tenant_id, kind, "new:" <> Ecto.UUID.generate()}

  @doc """
  The drafts with unsaved edits among a tenant's documents of `kind`, as
  `%{document_id => %{last_editor:, updated_at:, editing:}}`, for the
  list's draft badge. `editing` names who is editing the document now, on
  any instance (its live `Editing.Participant` rows, one read for the tenant).
  A failed read is logged and shows no badge.
  """
  @spec drafts(String.t(), :pipeline | :test | :request_draft) :: %{String.t() => map()}
  def drafts(tenant_id, kind) do
    Alternera.Editing.Draft
    |> Ash.Query.for_read(:dirty_for_kind, %{kind: kind})
    |> Ash.read(actor: Alternera.SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, drafts} ->
        editing = if drafts == [], do: %{}, else: editing_names(tenant_id, kind)

        Map.new(drafts, fn draft ->
          {draft.document_id,
           %{
             last_editor: draft.last_editor,
             updated_at: draft.updated_at,
             editing: Map.get(editing, draft.document_id, [])
           }}
        end)

      {:error, error} ->
        Logger.error("Drafts of tenant #{tenant_id} not read: #{inspect(error)}")
        %{}
    end
  end

  # Who edits each document of `kind` now, by document id: the names of
  # the live `:edit` rows, by name.
  defp editing_names(tenant_id, kind) do
    Alternera.Editing.Participant
    |> Ash.Query.filter(kind == ^kind and mode == :edit and last_seen > ago(90, :second))
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: Alternera.SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        rows
        |> Enum.group_by(& &1.document_id, & &1.name)
        |> Map.new(fn {id, names} -> {id, names |> Enum.reject(&is_nil/1) |> Enum.uniq()} end)

      {:error, error} ->
        Logger.error("Editing participants of tenant #{tenant_id} not read: #{inspect(error)}")
        %{}
    end
  end

  @doc """
  Who is in a document's draft now: its local session's participants and the
  live `Editing.Participant` rows of every instance, one entry per participant id,
  as `%{id, name, participant_kind, mode, focus}`. Empty when nobody is.
  """
  @spec participants(String.t(), :pipeline | :test, String.t()) :: [map()]
  def participants(tenant_id, kind, document_id) do
    local = local_participants({tenant_id, kind, document_id})

    rows =
      tenant_id
      |> live_rows(kind, document_id)
      |> Enum.map(&row_participant/1)

    Enum.uniq_by(local ++ rows, & &1.id)
  end

  @doc """
  The tenant's drafts with people in them, on any instance: a local session
  with participants, or live `Editing.Participant` rows. Each is `%{kind,
  document_id, name, rev, diverged, participants}`; `name` is the draft
  document's, "New pipeline" (or "New test") for a document not saved yet
  that has none.
  """
  @spec list(String.t()) :: [map()]
  def list(tenant_id) do
    # The test review's rows (`kind: :review`) are no document's.
    rows =
      tenant_id
      |> live_rows(nil, nil)
      |> Enum.reject(&(&1.kind == :review))
      |> Enum.group_by(&{&1.kind, &1.document_id})

    local =
      for {^tenant_id, kind, document_id} = key <- local_keys(),
          participants = local_participants(key),
          participants != [],
          into: %{},
          do: {{kind, document_id}, participants}

    keys = Enum.uniq(Map.keys(rows) ++ Map.keys(local))
    drafts = drafts_by_key(tenant_id, keys)

    keys
    |> Enum.map(fn {kind, document_id} = doc_key ->
      draft = Map.get(drafts, doc_key)

      participants =
        Map.get(local, doc_key) ||
          rows |> Map.get(doc_key, []) |> Enum.map(&row_participant/1)

      %{
        kind: kind,
        document_id: document_id,
        name: draft_name(draft, kind, document_id),
        rev: draft && draft.rev,
        diverged: draft != nil and draft.diverged_at != nil,
        participants: participants
      }
    end)
    |> Enum.sort_by(&{&1.name, &1.document_id})
  end

  defp local_keys, do: Registry.select(@registry, [{{:"$1", :_, :_}, [], [:"$1"]}])

  defp local_participants(key) do
    case lookup(key) do
      nil -> []
      pid -> snapshot_participants(key, pid)
    end
  end

  defp snapshot_participants(key, pid) do
    pid
    |> Session.snapshot()
    |> Map.fetch!(:participants)
    |> Enum.map(&Map.take(&1, [:id, :name, :participant_kind, :mode, :focus]))
  catch
    :exit, reason ->
      Logger.warning("Editing session #{inspect(key)} not reachable: #{inspect(reason)}")
      []
  end

  defp row_participant(row),
    do: %{
      id: row.participant_id,
      name: row.name,
      participant_kind: row.participant_kind,
      mode: row.mode,
      focus: row.focus,
      last_seen: row.last_seen
    }

  defp live_rows(tenant_id, kind, document_id) do
    query =
      Alternera.Editing.Participant
      |> Ash.Query.filter(last_seen > ago(90, :second))
      |> then(fn q -> if kind, do: Ash.Query.filter(q, kind == ^kind), else: q end)
      |> then(fn q ->
        if document_id, do: Ash.Query.filter(q, document_id == ^document_id), else: q
      end)

    case Ash.read(query, actor: Alternera.SystemActor.new(), tenant: tenant_id) do
      {:ok, rows} ->
        rows

      {:error, error} ->
        Logger.error("Editing participants of tenant #{tenant_id} not read: #{inspect(error)}")
        []
    end
  end

  defp drafts_by_key(_tenant_id, []), do: %{}

  defp drafts_by_key(tenant_id, keys) do
    ids = Enum.map(keys, &elem(&1, 1))

    Alternera.Editing.Draft
    |> Ash.Query.filter(document_id in ^ids)
    |> Ash.read(actor: Alternera.SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, drafts} ->
        Map.new(drafts, &{{&1.kind, &1.document_id}, &1})

      {:error, error} ->
        Logger.error("Drafts of tenant #{tenant_id} not read: #{inspect(error)}")
        %{}
    end
  end

  defp draft_name(%{document: %{"name" => name}}, _kind, _id)
       when is_binary(name) and name != "",
       do: name

  defp draft_name(_draft, :test, "new:" <> _), do: "New test"
  defp draft_name(_draft, :api_definition, "new:" <> _), do: "New API definition"
  defp draft_name(_draft, _kind, "new:" <> _), do: "New pipeline"
  defp draft_name(_draft, _kind, _id), do: "Untitled"

  @doc """
  Drops a document's unsaved edits: through its session when one runs (its
  participants follow), else on the draft row.
  """
  @spec discard(key(), term()) :: :ok | {:error, term()}
  def discard(key, actor) do
    # A session that stops as it is joined (its idle timer) is looked up
    # again (`Editing.Rejoin`): gone, its draft row is discarded instead.
    joined =
      Rejoin.run(
        fn -> running(key) end,
        fn pid ->
          with {:ok, participant_id, _snapshot} <- Session.join(pid, actor, mode: :edit),
               do: {:ok, pid, participant_id}
        end,
        "Discard of #{inspect(key)}"
      )

    case joined do
      {:ok, pid, participant_id} ->
        result = Session.discard(pid, participant_id)
        Session.leave(pid, participant_id)
        result

      {:error, :no_session} ->
        discard_row(key)

      {:error, reason} ->
        Logger.error("Draft #{inspect(key)} not discarded: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp running(key) do
    case lookup(key) do
      nil -> {:error, :no_session}
      pid -> {:ok, pid}
    end
  end

  defp discard_row({tenant_id, kind, document_id} = key) do
    Alternera.Editing.Draft
    |> Ash.Query.for_read(:by_key, %{kind: kind, document_id: document_id})
    |> Ash.read_one(actor: Alternera.SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        :ok

      {:ok, draft} ->
        with :ok <- Ash.destroy(draft, actor: Alternera.SystemActor.new(), tenant: tenant_id) do
          clear_loop_orphans(key, draft)
        end

      {:error, error} ->
        Logger.error("Draft #{inspect(key)} not read for discard: #{inspect(error)}")
        {:error, error}
    end
  end

  # A draft without a session: `Session.discard/2` does this for a live one.
  defp clear_loop_orphans({tenant_id, kind, _document_id}, draft)
       when kind in [:pipeline, "pipeline"] do
    LoopOrphans.clear(draft.document, tenant_id,
      made_after: DraftDiff.round_started_at(draft.log || [], draft.inserted_at)
    )
  end

  defp clear_loop_orphans(_key, _draft), do: :ok

  @doc """
  The draft row of `key`, or nil when there is none (never started, or a
  new document's draft gone with its session). Read as the system: the
  caller decides who may see it. A failed read is logged.
  """
  @spec draft(key()) :: {:ok, struct() | nil} | {:error, term()}
  def draft({tenant_id, kind, document_id} = key) do
    Alternera.Editing.Draft
    |> Ash.Query.for_read(:by_key, %{kind: kind, document_id: document_id})
    |> Ash.read_one(actor: Alternera.SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, draft} ->
        {:ok, draft}

      {:error, error} ->
        Logger.error("Draft #{inspect(key)} not read: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "How the draft of `key` ended (`Editing.EndedDrafts`), or `:error` while it has not."
  @spec ended(key()) :: {:ok, map()} | :error
  def ended(key), do: EndedDrafts.fetch(key)

  @doc "The running session of `key`, or nil."
  @spec lookup(key()) :: pid() | nil
  def lookup(key) do
    case Registry.lookup(@registry, key) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  The session of `key`, started when none runs. Options go to
  `Editing.Session.start_link/1`: `seed` (the fields a document not saved
  yet starts with), `base_seed` (the fields its changes are measured
  against, `seed` when not given: a document seeded apart from it starts
  with those changes unsaved), `idle_ms`. A new pipeline's draft that was created or
  discarded stays closed: `{:error, {:draft_ended, info}}`
  (`Editing.EndedDrafts`). One that merely idled out starts again. One
  whose session keeps crashing is not started for a while:
  `{:error, :crash_loop}` (`Editing.SessionCrashes`).
  """
  @spec open(key(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open(key, opts \\ []), do: open(key, opts, 5)

  @doc """
  Joins the session of `key` as `actor` (`Editing.Session.join/3`, with
  `join_opts`), opened first (`open/2`, with `open_opts`):
  `{:ok, pid, participant_id, snapshot}`, or the error of either. A session
  that stops on its idle timer between the two is opened and joined again
  (`Editing.Rejoin`); one that keeps stopping gives `{:error, :stopped}`.
  """
  @spec open_and_join(key(), term(), keyword(), keyword()) ::
          {:ok, pid(), String.t(), map()} | {:error, term()}
  def open_and_join(key, actor, join_opts \\ [], open_opts \\ []) do
    with_session(key, open_opts, fn pid ->
      with {:ok, participant_id, snapshot} <- Session.join(pid, actor, join_opts),
           do: {:ok, pid, participant_id, snapshot}
    end)
  end

  @doc """
  Opens the session of `key` (`open/2`) and runs `join` on it: for a
  caller whose join is more than one `Editing.Session.join/3` (watching
  when editing is refused, reusing a participant it already has). `join` runs
  again on a fresh session when the session stopped as it ran
  (`Editing.Rejoin`), so it must join and read, nothing more; its result
  is returned. An error from `open/2` is returned as it is.
  """
  @spec with_session(key(), keyword(), (pid() -> result)) :: result | {:error, term()}
        when result: term()
  def with_session(key, open_opts, join) do
    Rejoin.run(fn -> open(key, open_opts) end, join, "Editing session #{inspect(key)}")
  end

  # The registry forgets a stopped session a moment after it stopped: an
  # open in that moment finds, or is told it already started, a process
  # that is gone. Tried again a few times, 10 ms apart.
  defp open(key, opts, attempts) do
    result =
      case {EndedDrafts.fetch(key), lookup(key)} do
        {{:ok, info}, _session} ->
          {:error, {:draft_ended, info}}

        {:error, nil} ->
          if SessionCrashes.crash_loop?(key), do: {:error, :crash_loop}, else: start(key, opts)

        {:error, pid} ->
          {:ok, pid}
      end

    case result do
      {:ok, pid} when attempts > 1 ->
        if Process.alive?(pid) do
          result
        else
          Process.sleep(10)
          open(key, opts, attempts - 1)
        end

      other ->
        other
    end
  end

  defp start(key, opts) do
    # The opener's `$callers` and settings-cache instance go with the
    # session: under the test sandbox they are what lets it reach the
    # opener's database connection and settings, as a Task's would. In
    # production both are empty or the global ones.
    inherited = [
      callers: [self() | Process.get(:"$callers", [])],
      pdict: Alternera.SettingsCache.instance_pdict_entries()
    ]

    spec =
      {Session,
       opts
       |> Keyword.merge(inherited)
       |> Keyword.merge(key: key, name: {:via, Registry, {@registry, key}})}

    case DynamicSupervisor.start_child(SessionSupervisor, spec) do
      {:ok, pid} ->
        SessionCrashes.track(pid, key)
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      {:error, :max_children} = error ->
        Logger.warning("Editing session for #{inspect(key)} refused: too many open sessions")
        error

      {:error, reason} = error ->
        Logger.error("Editing session for #{inspect(key)} failed to start: #{inspect(reason)}")
        error
    end
  end
end
