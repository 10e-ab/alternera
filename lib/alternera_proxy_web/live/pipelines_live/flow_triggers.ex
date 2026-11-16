defmodule AlterneraProxyWeb.PipelinesLive.FlowTriggers do
  @moduledoc """
  The triggers that run a pipeline (`Pipelines.Trigger`), for the flow's
  Triggers sheet beside its Pipeline sheet (`FlowComponents`).

  Each is read as the signed-in user, with its last run from its state
  (`Pipelines.TriggerState`), and drawn as a row that opens it in the
  Workbench (`Workbench.TriggerItem`). The sheet's Add trigger opens a
  new trigger with this pipeline picked.

  The list is read when the flow is built (`FlowState.build/3`) and again
  when the tenant's triggers change (`Triggers.changed/1`, heard by the
  flow page and by the Workbench's flow tab).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Trigger
  alias AlterneraProxy.Pipelines.Triggers
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.TriggersTab
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.Settings.Shared.TimezoneHelpers

  @log "[FlowTriggers]"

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

  @doc "The triggers of `pipeline` (none for a pipeline not saved yet), as `user` reads them."
  @spec load(map(), boolean(), term()) :: [row()]
  def load(_pipeline, true = _new?, _user), do: []

  def load(pipeline, _new?, user) do
    tenant_id = pipeline.tenant_id

    Trigger
    |> Ash.Query.filter(tenant_id == ^tenant_id and pipeline_id == ^pipeline.id)
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, []} ->
        []

      {:ok, triggers} ->
        states = states(tenant_id, user, triggers)
        timezone = TimezoneHelpers.user_timezone(user)
        licensed = Licensing.feature_enabled?(:pipeline_triggers)
        now = DateTime.utc_now()

        Enum.map(triggers, fn trigger ->
          upcoming = upcoming(trigger, licensed, timezone, now)
          row(trigger, Map.get(states, trigger.id), upcoming)
        end)

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the triggers of pipeline #{pipeline.id}: #{inspect(error)}"
        )

        []
    end
  end

  @doc "`state` with its triggers read again, on a change to the tenant's triggers."
  @spec refresh(map(), term()) :: map()
  def refresh(%{pipeline: pipeline} = state, user) do
    %{state | triggers: load(pipeline, FlowState.new?(pipeline), user)}
  end

  @doc """
  Whether the flow shows the sheet: where triggers are licensed, or where
  the pipeline has some to show; never for a pipeline not saved yet, which
  a trigger cannot name.
  """
  @spec offered?(map()) :: boolean()
  def offered?(state) do
    not FlowState.new?(state) and
      (Map.get(state, :triggers, []) != [] or Licensing.feature_enabled?(:pipeline_triggers))
  end

  @doc "A row's next run as its viewer reads times, after `now`; nil when it has none."
  @spec next_run(row(), DateTime.t()) :: String.t() | nil
  def next_run(%{upcoming: upcoming}, now \\ DateTime.utc_now()) do
    Enum.find_value(upcoming, fn {at, text} ->
      if DateTime.compare(at, now) == :gt, do: text
    end)
  end

  # The trigger's next runs in the viewer's zone, read once with the list.
  defp upcoming(trigger, licensed, timezone, now) do
    case TriggersTab.next_runs(trigger, licensed, @upcoming, now) do
      {:ok, times} ->
        Enum.map(times, &{&1, FormatHelpers.format_timestamp(&1, timezone)})

      {:error, reason} ->
        Logger.warning("#{@log} No next run for trigger #{trigger.id}: #{reason}")
        []
    end
  end

  defp row(trigger, state, upcoming) do
    last =
      case state do
        %{last_runs: [last | _]} -> last
        _none -> nil
      end

    %{
      id: trigger.id,
      name: trigger.name,
      enabled: trigger.enabled,
      mode: trigger.mode,
      timing: TriggersTab.timing(trigger),
      upcoming: upcoming,
      last_outcome: last && last["outcome"]
    }
  end

  defp states(tenant_id, user, triggers) do
    case Triggers.states(tenant_id, actor: user, trigger_ids: Enum.map(triggers, & &1.id)) do
      {:ok, states} ->
        states

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the trigger states of tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end
end
