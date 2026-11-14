defmodule AlterneraProxyWeb.PipelinesLive.LastMatch do
  @moduledoc """
  A pipeline's last match: the newest recorded execution of the pipeline in
  the last day, read as the viewer in the tenant. `ActivityLinks` shows it
  as a link; the editor offers its exchange to the preview and to the
  Connected Exchange box. Also the two ways the pipeline pages write such a
  time: relative (`relative_time/1`) and absolute in the viewer's timezone
  (`absolute_time/2`).

  ## The query

  `pipeline_executions` is LIST-partitioned by tenant and each tenant's
  partition RANGE-partitioned on the UUIDv7 `id` by week, with the primary
  key `(tenant_id, id)`. The read is

      tenant_id = $t AND pipeline_id = $p AND id >= uuidv7_floor(now - 24h)
      ORDER BY id DESC LIMIT 1

  so the planner prunes to the tenant's partition and the weekly
  partition(s) covering the last day, and walks the primary key backwards
  from the newest row, filtering on `pipeline_id`. No index on
  `pipeline_id` is needed: the scan is bounded by the day (it was an hour;
  a busy tenant's pipeline that has not matched today scans its day). It reads
  recorded executions, so a match the tenant does not record is not counted.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Pipelines.RecordedCalls

  @window_seconds 86_400

  @typedoc "The execution found: when it ran and the exchange it ran on (nil when none was recorded)."
  @type match :: %{at: DateTime.t(), exchange_id: String.t() | nil}

  @doc """
  The newest execution of `pipeline_id` in the last day, as `user` in
  `tenant_id`: `{:ok, match}`, `:none`, or `:error` (logged) when it could
  not be read.
  """
  @spec fetch(String.t(), term(), String.t()) :: {:ok, match()} | :none | :error
  def fetch(pipeline_id, user, tenant_id) do
    floor = UUIDv7.from_datetime(DateTime.add(UUIDv7.now(), -@window_seconds, :second))

    # A match: a run inside a caller's step is not (`fetch_call/4` finds
    # those, `PipelineExecution.called?/1`), nor an Async scope's run on an
    # exchange of its own (`PipelineExecution.async_run?/1`).
    PipelineExecution
    |> Ash.Query.filter(
      pipeline_id == ^pipeline_id and id >= ^floor and not called and not async_run
    )
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:id, :exchange_id, :inserted_at])
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        :none

      {:ok, execution} ->
        {:ok, %{at: execution.inserted_at, exchange_id: execution.exchange_id}}

      {:error, error} ->
        Logger.error(
          "Failed to read the last execution of pipeline #{pipeline_id}: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  The newest `limit` executions of `pipeline_id` in the last day, newest
  first, as `user` in `tenant_id`, by the same bounded read as `fetch/3`:
  `{:ok, executions}` (each with its `summary`, for the steps' times), or
  `:error` (logged). The pipeline's expanded row reads them
  (`PipelinesLive.PipelineHealth`). Its Async scopes' runs are left out:
  they are counted apart from its requests (`async_failed`), and their
  steps are the scope's alone.
  """
  @spec recent(String.t(), term(), String.t(), pos_integer()) :: {:ok, [struct()]} | :error
  def recent(pipeline_id, user, tenant_id, limit) do
    floor = UUIDv7.from_datetime(DateTime.add(UUIDv7.now(), -@window_seconds, :second))

    PipelineExecution
    |> Ash.Query.filter(pipeline_id == ^pipeline_id and id >= ^floor and not async_run)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(limit)
    |> Ash.Query.select([
      :id,
      :exchange_id,
      :inserted_at,
      :method,
      :original_url,
      :success,
      :error_message,
      :execution_time_us,
      :summary
    ])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, executions} ->
        {:ok, executions}

      {:error, error} ->
        Logger.error(
          "Failed to read the recent executions of pipeline #{pipeline_id}: #{inspect(error)}"
        )

        :error
    end
  end

  # How many of the callers' newest executions a last call is looked for
  # in: a caller whose Call step runs the private pipeline only now and
  # then is not scanned further back than this.
  @call_scan 50

  @doc """
  A private pipeline's last call (`Pipelines.Private`: no request matches
  it): the newest execution in the last day of one of `caller_ids` whose
  recorded steps called `pipeline_id`, with its exchange, as `user` in
  `tenant_id`. `{:ok, match}`, `:none`, or `:error` (logged). It looks at
  the callers' newest #{@call_scan} executions in the day.
  """
  @spec fetch_call(String.t(), [String.t()], term(), String.t()) ::
          {:ok, match()} | :none | :error
  def fetch_call(_pipeline_id, [], _user, _tenant_id), do: :none

  def fetch_call(pipeline_id, caller_ids, user, tenant_id) do
    floor = UUIDv7.from_datetime(DateTime.add(UUIDv7.now(), -@window_seconds, :second))

    PipelineExecution
    |> Ash.Query.filter(pipeline_id in ^caller_ids and id >= ^floor)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(@call_scan)
    |> Ash.Query.select([:id, :exchange_id, :inserted_at, :summary])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, executions} ->
        case Enum.find(executions, &called?(Map.get(&1.summary || %{}, "steps"), pipeline_id)) do
          nil -> :none
          execution -> {:ok, %{at: execution.inserted_at, exchange_id: execution.exchange_id}}
        end

      {:error, error} ->
        Logger.error(
          "Failed to read the last call of pipeline #{pipeline_id} by #{inspect(caller_ids)}: " <>
            inspect(error)
        )

        :error
    end
  end

  # Whether recorded steps hold a call that ran `pipeline_id`, at any depth
  # (a Call's own `calls`, a container's steps, a Script's `pipeline.call`
  # entries: `RecordedCalls`).
  defp called?(steps, pipeline_id) when is_list(steps),
    do: Enum.any?(steps, &called?(&1, pipeline_id))

  defp called?(%{} = step, pipeline_id) do
    (RecordedCalls.call?(step) and RecordedCalls.callee_id(step) == pipeline_id) or
      step |> Map.values() |> Enum.any?(&(is_list(&1) and called?(&1, pipeline_id)))
  end

  defp called?(_other, _pipeline_id), do: false

  @doc ~s(How long ago `at` was: "just now", "N min ago", "N h ago".)
  @spec relative_time(DateTime.t()) :: String.t()
  def relative_time(%DateTime{} = at) do
    case DateTime.diff(DateTime.utc_now(), at, :second) do
      seconds when seconds < 60 -> "just now"
      seconds when seconds < 120 -> "1 min ago"
      seconds when seconds < 3600 -> "#{div(seconds, 60)} min ago"
      seconds -> "#{div(seconds, 3600)} h ago"
    end
  end

  @doc """
  `at` in the viewer's timezone, as the monitor formats a timestamp, with
  the zone's abbreviation; UTC when the user has none or it is unknown.
  """
  @spec absolute_time(DateTime.t(), term()) :: String.t()
  def absolute_time(%DateTime{} = at, current_user) do
    timezone = (current_user && Map.get(current_user, :timezone)) || "UTC"

    case DateTime.shift_zone(at, timezone) do
      {:ok, local} ->
        Calendar.strftime(local, "%Y-%m-%d %H:%M:%S %Z")

      {:error, reason} ->
        Logger.warning(
          "Cannot show a time in timezone #{inspect(timezone)}: #{inspect(reason)}; using UTC"
        )

        Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC")
    end
  end
end
