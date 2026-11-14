defmodule AlterneraProxy.Pipelines.Schedules do
  @moduledoc """
  Pipeline schedules (`Pipelines.Schedule`): a pipeline that runs on its
  own, on a cron expression, at an interval, or continuously as a queue
  consumer (`docs/PIPELINE_SCHEDULES_DESIGN.md`).

  Every node runs `Schedules.Supervisor` (started with the pipelines'
  service children, `Pipelines.ProxyHook`). Its `Schedules.Coordinator`
  reads the enabled schedules and starts a `Schedules.Runner` for each one
  this node should run; a runner starts the runs (`Schedules.Run`) and
  writes the schedule's state (`Schedules.State`).

  A write to a schedule calls `changed/1`, which tells every node's
  coordinator over PubSub; it reads the schedules again and starts, stops
  or restarts runners to match.

  Nothing runs without the `pipeline_schedules` licence, or where
  `config :alternera_proxy, :pipeline_schedules_enabled` is false (the
  test suite).
  """

  require Ash.Query

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules.Run
  alias AlterneraProxy.Pipelines.Schedules.Runner
  alias AlterneraProxy.Pipelines.ScheduleState

  @topic "pipeline_schedules"

  @doc "The PubSub topic a change to any tenant's schedules is announced on."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc """
  The PubSub topic a change to `tenant_id`'s schedules is announced on, for
  the pages that show them (the flow's Schedules sheet): a page hears its
  own tenant only, where the coordinators hear `topic/0`.
  """
  @spec tenant_topic(String.t()) :: String.t()
  def tenant_topic(tenant_id), do: "#{@topic}:#{tenant_id}"

  @doc "Tells every node, and the pages of the tenant, that `tenant_id`'s schedules changed."
  @spec changed(String.t() | nil) :: :ok
  def changed(tenant_id) do
    message = {:schedules_changed, tenant_id}
    Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, @topic, message)

    if tenant_id,
      do: Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, tenant_topic(tenant_id), message),
      else: :ok
  end

  @doc """
  The states (`Pipelines.ScheduleState`) of `tenant_id`'s schedules, by
  schedule id. `opts`: `:actor`, or `authorize?: false`; `:schedule_ids`
  to read those only. `{:error, error}` is the caller's to log.
  """
  @spec states(String.t(), keyword()) :: {:ok, %{String.t() => struct()}} | {:error, term()}
  def states(tenant_id, opts \\ []) do
    {ids, opts} = Keyword.pop(opts, :schedule_ids)

    ScheduleState
    |> Ash.Query.for_read(:for_tenant, %{tenant_id: tenant_id})
    |> then(fn query ->
      if ids, do: Ash.Query.filter(query, schedule_id in ^ids), else: query
    end)
    |> Ash.read(Keyword.put(opts, :tenant, tenant_id))
    |> case do
      {:ok, states} -> {:ok, Map.new(states, &{&1.schedule_id, &1})}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  The URL a scheduled run's exchange is recorded under starts with this
  (`http://schedules.alternera/<schedule name>`), which tells its
  pipeline executions apart from traffic's.
  """
  @spec run_url_prefix() :: String.t()
  def run_url_prefix, do: "http://#{Run.host()}/"

  @doc "Whether schedules run on this installation: licensed and switched on."
  @spec running?() :: boolean()
  def running? do
    Application.get_env(:alternera_proxy, :pipeline_schedules_enabled, true) and
      Licensing.feature_enabled?(:pipeline_schedules)
  end

  @doc """
  Starts one run of the enabled schedule `schedule_id` now, on the node that
  runs it: this one's runner if it has one, else the request goes to every
  node's coordinator (`Schedules.Coordinator`), and the node holding the
  schedule starts it (a spread consumer, one on each node running its
  loops). Returns `:ok` once it is asked, or `{:error, message}`
  when schedules do not run here (unlicensed or switched off).
  """
  @spec run_now(Schedule.t() | String.t()) :: :ok | {:error, String.t()}
  def run_now(%Schedule{mode: :consume}),
    do: {:error, "a consume schedule runs when a message arrives; it has no run to start"}

  def run_now(%Schedule{id: schedule_id}), do: run_now(schedule_id)

  def run_now(schedule_id) when is_binary(schedule_id) do
    cond do
      not running?() ->
        {:error, "schedules do not run on this installation: the feature is not licensed"}

      pid = Runner.whereis(schedule_id) ->
        GenServer.cast(pid, :run_now)

      true ->
        Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, @topic, {:run_now, schedule_id})
    end
  end
end
