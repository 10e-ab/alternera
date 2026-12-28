defmodule AlterneraWeb.PipelinesLive.FlowAlerts do
  @moduledoc """
  The flow's **Alerts** view (`FlowState`'s `details_tab: :alerts`): the
  pipeline's alerts left of the diagram (`AlterneraWeb.AlertsHere`, a
  component that reads and changes them itself), and on the diagram a
  mark on each step something watches ("Open", "1 rule").

  The state keeps what the diagram draws (`alerts`): `open`, the count the
  view's button shows; `marks` and `watching`, from
  `AlertsHere.flow_summary/3`; `lit`, the rule key whose steps are lit (a
  rule picked in the panel, or `"call:<step id>"` for a step clicked);
  `pick`, `{gen, step id}`, the call step clicked last, which the panel's
  rule form takes in. The count is read when the flow is built; the rest
  when the view is shown, and again when the panel changes a rule
  (`{:alerts_here_changed, :pipeline, id}`, `reload/2`).

  Alerts edits nothing of the pipeline: edit mode stops on the way in, as
  for Tests, and a step clicked is not selected. Rules are not part of a
  revision, so the view is not offered for an earlier one, nor for a new
  pipeline. A request's draft has its own changes to them
  (`Alerts.DraftRules`): there the panel and the marks show the rules as the
  draft will make them, and nothing is open.

  `gen` counts what may have changed the rules from outside the panel, which
  reads them again when it moves.
  """

  alias AlterneraWeb.AlertsHere

  alias AlterneraWeb.PipelinesLive.{
    FlowEditing,
    FlowGraph,
    FlowParallel,
    FlowRequestDraft,
    FlowState
  }

  @type t :: %{
          open: non_neg_integer(),
          marks: %{String.t() => String.t()},
          watching: %{String.t() => [String.t()]},
          lit: String.t() | nil,
          pick: {non_neg_integer(), String.t()} | nil,
          gen: non_neg_integer()
        }

  @doc "What a flow starts with: the open count of a saved pipeline at its current revision."
  @spec initial(map(), String.t(), term(), boolean()) :: t()
  def initial(_pipeline, _tenant_id, _user, true = _new_or_historical?), do: empty(0)

  def initial(pipeline, tenant_id, user, false),
    do:
      empty(
        if FlowRequestDraft.draft?(pipeline),
          do: 0,
          else: AlertsHere.open_count(tenant_id, user, pipeline.id)
      )

  defp empty(open), do: %{open: open, marks: %{}, watching: %{}, lit: nil, pick: nil, gen: 0}

  @doc "Whether the view can be shown: a saved pipeline at its current revision."
  @spec available?(FlowState.t()) :: boolean()
  def available?(state),
    do: not (FlowState.new?(state) or FlowState.historical?(state))

  @doc "The view shown: edit mode stopped, the canvas drawn, the marks read."
  @spec enter(FlowState.t(), term()) :: FlowState.t()
  def enter(state, user) do
    if available?(state) do
      state
      |> FlowEditing.stand_down()
      |> FlowParallel.set_layout("canvas", user)
      |> Map.merge(%{details_tab: :alerts, selected: nil})
      |> reload(user)
    else
      state
    end
  end

  @doc "The marks and the count read again (the panel changed a rule or an alert)."
  @spec reload(FlowState.t(), term()) :: FlowState.t()
  def reload(state, user) do
    row = FlowRequestDraft.row(state)
    summary = AlertsHere.flow_summary(state.tenant_id, user, state.pipeline, row)
    alerts = Map.merge(state.alerts || empty(0), summary)
    %{state | alerts: %{alerts | lit: default_lit(alerts), gen: alerts.gen + 1}}
  end

  @doc """
  `fresh`, the flow `state` read again: the view goes on with what is lit in
  it, and reads the rules again while it is the one shown.
  """
  @spec keep(FlowState.t(), FlowState.t(), term()) :: FlowState.t()
  def keep(%{details_tab: :alerts} = fresh, %{alerts: %{} = alerts}, user),
    do: reload(%{fresh | alerts: alerts}, user)

  def keep(fresh, _state, _user), do: fresh

  # What is lit when nothing was picked: the step of an open alert.
  defp default_lit(%{lit: lit}) when is_binary(lit), do: lit

  defp default_lit(%{marks: marks}) do
    Enum.find_value(marks, fn {id, mark} -> mark == "Open" && "step:" <> id end)
  end

  @doc "A rule picked in the panel: its steps lit, or none when it was lit already."
  @spec light(FlowState.t(), String.t()) :: FlowState.t()
  def light(%{alerts: %{lit: key}} = state, key), do: put_in(state.alerts.lit, nil)
  def light(%{alerts: %{}} = state, key), do: put_in(state.alerts.lit, key)
  def light(state, _key), do: state

  @doc """
  A step clicked in the view: a call step is lit and handed to the panel
  (`pick`), which fills in its rule form with it when the form is open; a
  Raise an alert step lights itself.
  """
  @spec pick(FlowState.t(), String.t()) :: FlowState.t()
  def pick(%{alerts: %{} = alerts} = state, path) do
    case FlowGraph.find(state.flow, path) do
      %{kind: :step, plugin: "request", id: id} ->
        {gen, _} = alerts.pick || {0, nil}
        %{state | alerts: %{alerts | pick: {gen + 1, id}, lit: "call:" <> id}}

      %{kind: :step, plugin: "raise_alert", id: id} ->
        light(state, "step:" <> id)

      _other ->
        state
    end
  end

  def pick(state, _path), do: state

  @doc "The ids of the steps lit, for the diagram."
  @spec lit_steps(FlowState.t()) :: MapSet.t(String.t())
  def lit_steps(%{details_tab: :alerts, alerts: %{lit: "call:" <> id}}), do: MapSet.new([id])

  def lit_steps(%{details_tab: :alerts, alerts: %{lit: key, watching: watching}})
      when is_binary(key),
      do: MapSet.new(Map.get(watching, key, []))

  def lit_steps(_state), do: MapSet.new()

  @doc "Each step's mark in the view, by step id; none in the other views."
  @spec marks(FlowState.t()) :: %{String.t() => String.t()}
  def marks(%{details_tab: :alerts, alerts: %{marks: marks}}), do: marks
  def marks(_state), do: %{}
end
