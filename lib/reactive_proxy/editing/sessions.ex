defmodule ReactiveProxy.Editing.Sessions do
  @moduledoc """
  Finds or starts the editing session of a document (`Editing.Session`).

  A key is `{tenant_id, kind, document_id}`: `kind` is `:pipeline` (tests
  follow), `document_id` the row id, or `"new:" <> uuid` for a document
  not saved yet. At most one session per key runs on an instance; the
  registry decides a race between two openers and both get the winner.
  """

  require Ash.Query
  require Logger

  alias ReactiveProxy.Editing.Session
  alias ReactiveProxy.Editing.SessionSupervisor

  @registry ReactiveProxy.Editing.SessionRegistry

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
  any instance (its live `Editing.Client` rows, one read for the tenant).
  A failed read is logged and shows no badge.
  """
  @spec drafts(String.t(), :pipeline | :test) :: %{String.t() => map()}
  def drafts(tenant_id, kind) do
    ReactiveProxy.Editing.Draft
    |> Ash.Query.for_read(:dirty_for_kind, %{kind: kind})
    |> Ash.read(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)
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
    ReactiveProxy.Editing.Client
    |> Ash.Query.filter(kind == ^kind and mode == :edit and last_seen > ago(90, :second))
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        rows
        |> Enum.group_by(& &1.document_id, & &1.name)
        |> Map.new(fn {id, names} -> {id, names |> Enum.reject(&is_nil/1) |> Enum.uniq()} end)

      {:error, error} ->
        Logger.error("Editing clients of tenant #{tenant_id} not read: #{inspect(error)}")
        %{}
    end
  end

  @doc """
  Drops a document's unsaved edits: through its session when one runs (its
  clients follow), else on the draft row.
  """
  @spec discard(key(), term()) :: :ok | {:error, term()}
  def discard({tenant_id, kind, document_id} = key, actor) do
    case lookup(key) do
      nil ->
        ReactiveProxy.Editing.Draft
        |> Ash.Query.for_read(:by_key, %{kind: kind, document_id: document_id})
        |> Ash.read_one(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)
        |> case do
          {:ok, nil} ->
            :ok

          {:ok, draft} ->
            Ash.destroy(draft, actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

          {:error, error} ->
            Logger.error("Draft #{inspect(key)} not read for discard: #{inspect(error)}")
            {:error, error}
        end

      pid ->
        with {:ok, client_id, _snapshot} <- Session.join(pid, actor, mode: :edit) do
          result = Session.discard(pid, client_id)
          Session.leave(pid, client_id)
          result
        end
    end
  end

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
  yet starts with), `idle_ms`.
  """
  @spec open(key(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open(key, opts \\ []), do: open(key, opts, 5)

  # The registry forgets a stopped session a moment after it stopped: an
  # open in that moment finds, or is told it already started, a process
  # that is gone. Tried again a few times, 10 ms apart.
  defp open(key, opts, attempts) do
    result =
      case lookup(key) do
        nil -> start(key, opts)
        pid -> {:ok, pid}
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
      pdict: ReactiveProxy.SettingsCache.instance_pdict_entries()
    ]

    spec =
      {Session,
       opts
       |> Keyword.merge(inherited)
       |> Keyword.merge(key: key, name: {:via, Registry, {@registry, key}})}

    case DynamicSupervisor.start_child(SessionSupervisor, spec) do
      {:ok, pid} ->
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
