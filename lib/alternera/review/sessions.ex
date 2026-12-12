defmodule Alternera.Review.Sessions do
  @moduledoc """
  Finds or starts a tenant's review session (`Review.Session`). One runs per
  tenant on an instance, registered in `Alternera.Review.SessionRegistry`
  and started under `Editing.SessionSupervisor`, whose cap it shares with
  the editing sessions.
  """

  require Logger

  alias Alternera.Editing.Rejoin
  alias Alternera.Editing.SessionCrashes
  alias Alternera.Editing.SessionSupervisor
  alias Alternera.Review.Session

  @registry Alternera.Review.SessionRegistry

  @doc "The running review session of `tenant_id`, or nil."
  @spec lookup(String.t()) :: pid() | nil
  def lookup(tenant_id) do
    case Registry.lookup(@registry, tenant_id) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  The review session of `tenant_id`, started when none runs. Options go to
  `Review.Session`: `idle_ms`, `heartbeat_ms`, `lease_ms`, `rate_per_s`.
  One that keeps crashing is not started for a while: `{:error,
  :crash_loop}` (`Editing.SessionCrashes`, under the key
  `{:review, tenant_id}`).
  """
  @spec open(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open(tenant_id, opts \\ []), do: open(tenant_id, opts, 5)

  @doc """
  Opens the tenant's review session (`open/2`, with `open_opts`) and joins
  it as `actor` (`Review.Session.join/3`, with `join_opts`):
  `{:ok, pid, participant_id, snapshot}`, or the error of either. A session
  that stops on its idle timer between the two is opened and joined again
  (`Editing.Rejoin`); one that keeps stopping gives `{:error, :stopped}`.
  """
  @spec open_and_join(String.t(), term(), keyword(), keyword()) ::
          {:ok, pid(), String.t(), map()} | {:error, term()}
  def open_and_join(tenant_id, actor, join_opts \\ [], open_opts \\ []) do
    Rejoin.run(
      fn -> open(tenant_id, open_opts) end,
      fn pid ->
        with {:ok, participant_id, snapshot} <- Session.join(pid, actor, join_opts),
             do: {:ok, pid, participant_id, snapshot}
      end,
      "Review session of tenant #{tenant_id}"
    )
  end

  # The registry forgets a stopped session a moment after it stopped, as
  # with `Editing.Sessions.open/2`: tried again a few times, 10 ms apart.
  defp open(tenant_id, opts, attempts) do
    result =
      case lookup(tenant_id) do
        nil ->
          if SessionCrashes.crash_loop?({:review, tenant_id}),
            do: {:error, :crash_loop},
            else: start(tenant_id, opts)

        pid ->
          {:ok, pid}
      end

    case result do
      {:ok, pid} when attempts > 1 ->
        if Process.alive?(pid) do
          result
        else
          Process.sleep(10)
          open(tenant_id, opts, attempts - 1)
        end

      other ->
        other
    end
  end

  defp start(tenant_id, opts) do
    # The opener's `$callers` and settings-cache instance go with the
    # session, for the test sandbox, as `Editing.Sessions` does.
    inherited = [
      callers: [self() | Process.get(:"$callers", [])],
      pdict: Alternera.SettingsCache.instance_pdict_entries()
    ]

    spec =
      {Session,
       opts
       |> Keyword.merge(inherited)
       |> Keyword.merge(tenant_id: tenant_id, name: {:via, Registry, {@registry, tenant_id}})}

    case DynamicSupervisor.start_child(SessionSupervisor, spec) do
      {:ok, pid} ->
        SessionCrashes.track(pid, {:review, tenant_id})
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      {:error, :max_children} = error ->
        Logger.warning("Review session for tenant #{tenant_id} refused: too many open sessions")
        error

      {:error, reason} = error ->
        Logger.error("Review session for tenant #{tenant_id} failed to start: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Who is in the tenant's review now, on any instance: the local session's
  participants and the other instances' live rows, one entry per participant id, as
  `%{id, name, participant_kind, mode, focus}`. Read without joining, for the
  list's "reviewing" chip and `list_review_items`.
  """
  @spec participants(String.t()) :: [map()]
  def participants(tenant_id) do
    local =
      case lookup(tenant_id) do
        nil -> []
        pid -> local_participants(tenant_id, pid)
      end

    rows =
      Alternera.Editing.Participant
      |> Ash.Query.for_read(:for_draft, %{kind: :review, document_id: Session.document_id()})
      |> Ash.read(actor: Alternera.SystemActor.new(), tenant: tenant_id)
      |> case do
        {:ok, rows} ->
          Enum.map(rows, fn row ->
            %{
              id: row.participant_id,
              name: row.name,
              participant_kind: row.participant_kind,
              mode: row.mode,
              focus: row.focus
            }
          end)

        {:error, error} ->
          Logger.error("Review participants of tenant #{tenant_id} not read: #{inspect(error)}")
          []
      end

    Enum.uniq_by(local ++ rows, & &1.id)
  end

  defp local_participants(tenant_id, pid) do
    pid
    |> Session.snapshot()
    |> Map.fetch!(:participants)
    |> Enum.map(&Map.take(&1, [:id, :name, :participant_kind, :mode, :focus]))
  catch
    :exit, reason ->
      Logger.warning("Review session of tenant #{tenant_id} not reachable: #{inspect(reason)}")
      []
  end

  @doc """
  Who is on each item now, as `%{item => [name]}`, from `participants/1`;
  `except` leaves one participant out (the asker's own).
  """
  @spec claims(String.t(), String.t() | nil) :: %{String.t() => [String.t()]}
  def claims(tenant_id, except \\ nil) do
    tenant_id
    |> participants()
    |> Enum.reject(&(is_nil(&1.focus) or &1.id == except))
    |> Enum.group_by(& &1.focus, & &1.name)
    |> Map.new(fn {item, names} -> {item, Enum.uniq(names)} end)
  end
end
