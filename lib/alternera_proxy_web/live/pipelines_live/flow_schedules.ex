defmodule AlterneraProxyWeb.PipelinesLive.FlowSchedules do
  @moduledoc """
  The schedules that run a pipeline (`Pipelines.Schedule`), for the flow's
  Schedules sheet beside its Pipeline sheet (`FlowComponents`).

  Each is read as the signed-in user, with its last run from its state
  (`Pipelines.ScheduleState`), and drawn as a row that opens it in the
  Workbench (`Workbench.ScheduleItem`). The sheet's Add schedule opens a
  new schedule with this pipeline picked.

  The list is read when the flow is built (`FlowState.build/3`) and again
  when the tenant's schedules change (`Schedules.changed/1`, heard by the
  flow page and by the Workbench's flow tab).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.SchedulesTab
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.Settings.Shared.TimezoneHelpers

  @log "[FlowSchedules]"

  @type row :: %{
          id: String.t(),
          name: String.t(),
          enabled: boolean(),
          mode: atom(),
          timing: String.t(),
          upcoming: [{DateTime.t(), String.t()}],
          last_outcome: String.t() | nil
        }

  # How many next runs a row keeps, so it still names one after the first
  # has passed and before the list is read again.
  @upcoming 3

  @doc "The schedules of `pipeline` (none for a pipeline not saved yet), as `user` reads them."
  @spec load(map(), boolean(), term()) :: [row()]
  def load(_pipeline, true = _new?, _user), do: []

  def load(pipeline, _new?, user) do
    tenant_id = pipeline.tenant_id

    Schedule
    |> Ash.Query.filter(tenant_id == ^tenant_id and pipeline_id == ^pipeline.id)
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, []} ->
        []

      {:ok, schedules} ->
        states = states(tenant_id, user, schedules)
        timezone = TimezoneHelpers.user_timezone(user)
        licensed = Licensing.feature_enabled?(:pipeline_schedules)
        now = DateTime.utc_now()

        Enum.map(schedules, fn schedule ->
          upcoming = upcoming(schedule, licensed, timezone, now)
          row(schedule, Map.get(states, schedule.id), upcoming)
        end)

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the schedules of pipeline #{pipeline.id}: #{inspect(error)}"
        )

        []
    end
  end

  @doc "`state` with its schedules read again, on a change to the tenant's schedules."
  @spec refresh(map(), term()) :: map()
  def refresh(%{pipeline: pipeline} = state, user) do
    %{state | schedules: load(pipeline, FlowState.new?(pipeline), user)}
  end

  @doc """
  Whether the flow shows the sheet: where schedules are licensed, or where
  the pipeline has some to show; never for a pipeline not saved yet, which
  a schedule cannot name.
  """
  @spec offered?(map()) :: boolean()
  def offered?(state) do
    not FlowState.new?(state) and
      (Map.get(state, :schedules, []) != [] or Licensing.feature_enabled?(:pipeline_schedules))
  end

  @doc "A row's next run as its viewer reads times, after `now`; nil when it has none."
  @spec next_run(row(), DateTime.t()) :: String.t() | nil
  def next_run(%{upcoming: upcoming}, now \\ DateTime.utc_now()) do
    Enum.find_value(upcoming, fn {at, text} ->
      if DateTime.compare(at, now) == :gt, do: text
    end)
  end

  # The schedule's next runs in the viewer's zone, read once with the list.
  defp upcoming(schedule, licensed, timezone, now) do
    case SchedulesTab.next_runs(schedule, licensed, @upcoming, now) do
      {:ok, times} ->
        Enum.map(times, &{&1, FormatHelpers.format_timestamp(&1, timezone)})

      {:error, reason} ->
        Logger.warning("#{@log} No next run for schedule #{schedule.id}: #{reason}")
        []
    end
  end

  defp row(schedule, state, upcoming) do
    last =
      case state do
        %{last_runs: [last | _]} -> last
        _none -> nil
      end

    %{
      id: schedule.id,
      name: schedule.name,
      enabled: schedule.enabled,
      mode: schedule.mode,
      timing: SchedulesTab.timing(schedule),
      upcoming: upcoming,
      last_outcome: last && last["outcome"]
    }
  end

  defp states(tenant_id, user, schedules) do
    case Schedules.states(tenant_id, actor: user, schedule_ids: Enum.map(schedules, & &1.id)) do
      {:ok, states} ->
        states

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the schedule states of tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end
end
