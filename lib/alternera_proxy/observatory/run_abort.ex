defmodule AlterneraProxy.Observatory.RunAbort do
  @moduledoc """
  Stopping an Observatory run that is already under way.

  A run is three things at once — a database row, an Oban job, and (once it
  starts) an operating-system process tree running a shell script — so an
  abort has to reach all three or the run comes back:

    1. the ROW is marked `:cancelled`, and `TestRun`'s `:complete` action
       refuses to relabel a cancelled run afterwards, so the worker unwinding
       a moment later cannot overwrite the operator's decision;
    2. the QUEUED JOBS for the run are cancelled, so a follow-on protocol or
       suite in the same batch does not start after the abort;
    3. the RUNNING WORKER is signalled over PubSub. It is blocked in a
       `receive` loop draining the runner's output, so the message lands
       there directly and it kills the process group.

  Step 3 is best-effort by design: the worker may live on another node, or
  the run may be `:pending` with no process at all. Steps 1 and 2 are what
  make the abort stick regardless — the worst case is a runner script that
  keeps going until the port timeout, against a run already recorded as
  cancelled.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.ObanRepo
  alias AlterneraProxy.Observatory.TestRun

  import Ecto.Query

  @abortable [:pending, :running]

  @run_types [:system, :load, :conformance, :download]

  @doc "The topic a run's worker listens on for its own abort signal."
  @spec topic(String.t()) :: String.t()
  def topic(run_id), do: "observatory:abort:#{run_id}"

  @doc """
  Aborts `run_id`.

  Returns `{:ok, run}` when the run was pending or running, `{:error,
  :not_abortable}` when it had already finished (abort is not a way to
  rewrite history), or `{:error, reason}`.
  """
  @spec abort(String.t(), term(), keyword()) :: {:ok, TestRun.t()} | {:error, term()}
  def abort(run_id, actor, opts \\ []) do
    reason = Keyword.get(opts, :reason, "Aborted by operator")

    with {:ok, run} <- fetch(run_id, actor),
         :ok <- abortable(run) do
      signal_worker(run_id)
      cancel_jobs(run_id)

      case TestRun.cancel(run, %{reason: reason}, actor: actor) do
        {:ok, cancelled} ->
          Logger.info("Observatory: run #{run_id} aborted (#{reason})")
          TestRun.broadcast_run_completed(run_id)
          {:ok, cancelled}

        {:error, error} ->
          Logger.error("Observatory: failed to mark run #{run_id} cancelled: #{inspect(error)}")
          {:error, error}
      end
    end
  end

  @doc """
  Aborts the run of `type` that is currently executing.

  There is at most one — every trigger refuses to start a second — so this is
  the "stop what is running now" the operator means when they hit the button.
  """
  @spec abort_current(atom(), term(), keyword()) ::
          {:ok, TestRun.t()} | {:error, :none_running | term()}
  def abort_current(type, actor, opts \\ []) do
    case runs_of(type, [:running], actor) do
      [run | _] -> abort(run.id, actor, opts)
      [] -> {:error, :none_running}
    end
  end

  @doc """
  Cancels every QUEUED run of `type` — the ones that have not started.

  Separate from `abort_current/3` on purpose: clearing a queue that built up
  behind a long run is a different decision from killing the run in flight,
  and an operator who wants one rarely wants the other.

  Returns `{:ok, count}`; `{:ok, 0}` when the queue was already empty.
  """
  @spec abort_queued(atom(), term(), keyword()) :: {:ok, non_neg_integer()}
  def abort_queued(type, actor, opts \\ []) do
    cancelled =
      type
      |> runs_of([:pending], actor)
      |> Enum.count(fn run -> match?({:ok, _}, abort(run.id, actor, opts)) end)

    {:ok, cancelled}
  end

  @doc """
  What is abortable right now, per run type:
  `%{system: %{running: run_id | nil, queued: n}, ...}`.

  One query for the whole page: the trigger row needs this for every type it
  can show, and asking per type would be four round trips on every refresh.
  """
  @spec abortable_by_type(term()) :: %{
          atom() => %{running: String.t() | nil, queued: non_neg_integer()}
        }
  def abortable_by_type(actor) do
    empty = Map.new(@run_types, &{&1, %{running: nil, queued: 0}})

    case Ash.read(Ash.Query.filter(TestRun, status in ^@abortable), actor: actor) do
      {:ok, runs} ->
        Enum.reduce(runs, empty, fn run, acc ->
          case Map.fetch(acc, run.type) do
            {:ok, %{running: running, queued: queued}} ->
              entry =
                case run.status do
                  :running -> %{running: running || run.id, queued: queued}
                  :pending -> %{running: running, queued: queued + 1}
                end

              Map.put(acc, run.type, entry)

            :error ->
              acc
          end
        end)

      {:error, error} ->
        Logger.error("Observatory: could not read abortable runs: #{inspect(error)}")
        empty
    end
  end

  defp runs_of(type, statuses, actor) do
    query =
      TestRun
      |> Ash.Query.filter(type == ^type and status in ^statuses)
      |> Ash.Query.sort(inserted_at: :asc)

    case Ash.read(query, actor: actor) do
      {:ok, runs} ->
        runs

      {:error, error} ->
        Logger.error("Observatory: could not read #{type} runs to abort: #{inspect(error)}")
        []
    end
  end

  defp fetch(run_id, actor) do
    case Ash.get(TestRun, run_id, actor: actor) do
      {:ok, run} ->
        {:ok, run}

      {:error, error} ->
        Logger.error("Observatory: cannot abort unknown run #{run_id}: #{inspect(error)}")
        {:error, :not_found}
    end
  end

  defp abortable(%TestRun{status: status}) when status in @abortable, do: :ok
  defp abortable(%TestRun{}), do: {:error, :not_abortable}

  # The worker is blocked in its output-collection receive, so the message is
  # delivered straight into that loop. Cluster-wide, because the run executes
  # on the instance that started it, which need not be the one serving this
  # operator's browser.
  defp signal_worker(run_id) do
    Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, topic(run_id), {:abort_run, run_id})
  end

  # Jobs not yet executing: the rest of a multi-protocol or multi-suite batch.
  # Matched by run id so a job merely waiting behind this one (the observatory
  # queues have concurrency 1) is left alone.
  defp cancel_jobs(run_id) do
    query =
      from(j in Oban.Job,
        where: j.state in ["available", "scheduled", "retryable"],
        where: fragment("?->>'run_id' = ?", j.args, ^run_id)
      )

    query
    |> ObanRepo.all()
    |> Enum.each(fn job ->
      case Oban.cancel_job(job) do
        :ok ->
          Logger.info("Observatory: cancelled queued job #{job.id} for aborted run #{run_id}")

        {:error, error} ->
          Logger.error(
            "Observatory: failed to cancel job #{job.id} for aborted run #{run_id}: " <>
              inspect(error)
          )
      end
    end)
  end
end
