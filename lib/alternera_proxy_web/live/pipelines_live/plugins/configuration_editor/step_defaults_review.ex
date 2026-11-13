defmodule AlterneraProxyWeb.PipelinesLive.Plugins.ConfigurationEditor.StepDefaultsReview do
  @moduledoc """
  The review that applies a changed step default to the steps that exist
  (`Plugins.Configuration.StepDefaults`, `docs/user/pipelines.md`, *Step
  defaults*).

  A pipeline's step defaults only prepopulate new steps. When the draft's
  defaults for a plugin differ from the saved pipeline's and steps of that
  plugin in the draft are not on the new default, the Configuration step's
  plugin group shows a callout with the count of those on the previous
  default (or none) and **Apply to steps…**,
  which opens this review: each such step's On error and timeout, now and
  after, a tick per step, and the pipeline's tests. The steps still on the
  previous default, or on none, are ticked; a step whose value is its
  author's own choice is listed unticked (`StepDefaults.holders/3`).

  **Apply** hands the ticked steps' new values to the pipeline editor that
  hosts the step editor (`%{apply_step_defaults: changes}` by
  `send_update/2`: the Parallel editor's tree or the flow's draft), so they
  go into the draft as any other edit and the pipeline's next save saves
  them with the Configuration step. Its tests are listed because a step's
  On error or timeout can change what they see; they run as always.

  It reads the saved pipeline and the open draft by the pipeline's id, so
  both hosts need pass nothing beyond the step editor's usual assigns.
  """

  use AlterneraProxyWeb, :html

  require Logger

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Plugins.Configuration.StepDefaults
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.PipelineTest

  @typedoc "One plugin's changed default and the steps it would change."
  @type item :: %{
          plugin: String.t(),
          previous: map(),
          current: map(),
          holders: [map()],
          summary: String.t()
        }

  @doc """
  Per plugin id among `plugin_ids` (the ones the Configuration step names),
  the review of its changed default; `%{}` when nothing is open or nothing
  changed. `names` gives the plugins' names for the summary.
  """
  @spec for_plugins(String.t() | nil, term(), [String.t()], %{String.t() => String.t()}) ::
          %{String.t() => item()}
  def for_plugins(_tenant_id, _pipeline_id, [], _names), do: %{}
  def for_plugins(nil, _pipeline_id, _plugin_ids, _names), do: %{}
  def for_plugins(_tenant_id, nil, _plugin_ids, _names), do: %{}

  def for_plugins(tenant_id, pipeline_id, plugin_ids, names) do
    with %{} = draft <- draft(tenant_id, pipeline_id),
         %{} = stored <- stored(tenant_id, pipeline_id) do
      previous = StepDefaults.of_flow(stored)
      current = StepDefaults.of_flow(draft)

      for id <- plugin_ids,
          prev = Map.get(previous, id, %{}),
          cur = Map.get(current, id, %{}),
          prev != cur,
          holders = StepDefaults.holders(draft, id, {prev, cur}),
          Enum.any?(holders, & &1.ticked),
          into: %{} do
        {id,
         %{
           plugin: id,
           previous: prev,
           current: cur,
           holders: holders,
           summary: summary(Map.get(names, id) || id, holders)
         }}
      end
    else
      _none -> %{}
    end
  end

  # The open draft's document; nil when nobody has the pipeline open (a
  # saved pipeline has no change to review then).
  defp draft(tenant_id, pipeline_id) do
    case Sessions.lookup(Sessions.key(tenant_id, :pipeline, to_string(pipeline_id))) do
      nil -> nil
      pid -> Session.snapshot(pid).document
    end
  catch
    :exit, reason ->
      Logger.warning(
        "StepDefaultsReview: the draft of pipeline #{pipeline_id} could not be read: #{inspect(reason)}"
      )

      nil
  end

  defp stored(tenant_id, pipeline_id) do
    case Ash.get(Pipeline, pipeline_id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, pipeline} ->
        pipeline

      {:error, error} ->
        Logger.warning(
          "StepDefaultsReview: pipeline #{pipeline_id} could not be read: #{inspect(error)}"
        )

        nil
    end
  end

  defp summary(name, holders) do
    {ticked, own} = Enum.split_with(holders, & &1.ticked)
    what = holders |> Enum.flat_map(& &1.keys) |> Enum.uniq() |> what()
    count = length(ticked)
    base = "#{count} #{name} #{steps(count)} in this pipeline #{hold(count)} the old #{what}"

    case length(own) do
      0 -> base <> "."
      1 -> base <> "; 1 more holds a value of its own."
      others -> base <> "; #{others} more hold values of their own."
    end
  end

  defp steps(1), do: "step"
  defp steps(_count), do: "steps"
  defp hold(1), do: "holds"
  defp hold(_count), do: "hold"

  defp what(["on_error"]), do: "On error"
  defp what(["timeout_ms"]), do: "timeout"
  defp what(_both), do: "On error and timeout"

  @doc "The names of the pipeline's tests, for the review; `[]` when they cannot be read (logged)."
  @spec tests(String.t(), term()) :: [String.t()]
  def tests(tenant_id, pipeline_id) do
    case PipelineTest.list_for_pipeline(pipeline_id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, tests} ->
        tests |> Enum.map(& &1.name) |> Enum.sort()

      {:error, error} ->
        Logger.warning(
          "StepDefaultsReview: the tests of pipeline #{pipeline_id} could not be read: #{inspect(error)}"
        )

        []
    end
  end

  @doc """
  What Apply hands the pipeline editor: per ticked step id, the new value
  of each key it differs in (On error as it acts, a timeout of nil
  removing the step's own).
  """
  @spec changes(item(), MapSet.t(String.t())) :: %{String.t() => map()}
  def changes(item, ticked) do
    for holder <- item.holders, MapSet.member?(ticked, holder.id), into: %{} do
      {holder.id, Map.new(holder.keys, &{&1, new_value(item, &1)})}
    end
  end

  defp new_value(item, "on_error"),
    do: Map.get(item.current, "on_error") || Step.initial_policy(item.plugin)

  defp new_value(item, key), do: Map.get(item.current, key)

  @doc "The steps ticked when the review opens: those on the previous default or none."
  @spec initially_ticked(item()) :: MapSet.t(String.t())
  def initially_ticked(item),
    do: item.holders |> Enum.filter(& &1.ticked) |> MapSet.new(& &1.id)

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :item, :map, required: true
  attr :ticked, :any, required: true, doc: "a MapSet of the ticked step ids"
  attr :tests, :list, required: true
  attr :myself, :any, required: true

  @doc "The review's modal."
  def modal(assigns) do
    assigns = assign(assigns, count: MapSet.size(assigns.ticked))

    ~H"""
    <.alternera_modal
      id={@id}
      title={"Apply #{@name}'s new step defaults"}
      size="lg"
      on_cancel="step_defaults_cancel"
      on_cancel_target={@myself}
    >
      <:body>
        <p class="text-sm text-gray-600 dark:text-gray-300 mb-3">
          New {@name} steps in this pipeline now start with {defaults_text(@item.current)}; before, with {defaults_text(
            @item.previous
          )}. The steps below hold something else. A ticked step takes the new default; the steps are changed in the draft and saved with it.
        </p>
        <form id={"#{@id}-form"} phx-change="step_defaults_tick" phx-target={@myself}>
          <table class="alternera-table alternera-table-compact text-sm">
            <thead>
              <tr>
                <th class="w-8"><span class="sr-only">Apply</span></th>
                <th>Step</th>
                <th>Now</th>
                <th>Becomes</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={holder <- @item.holders} id={"#{@id}-step-#{holder.id}"}>
                <td>
                  <input
                    type="checkbox"
                    id={"#{@id}-tick-#{holder.id}"}
                    name={"ticked[#{holder.id}]"}
                    value="true"
                    checked={MapSet.member?(@ticked, holder.id)}
                    aria-label={"Apply to #{holder.id}"}
                    class="alternera-check"
                  />
                  <input type="hidden" name={"seen[#{holder.id}]"} value="true" />
                </td>
                <td class="font-mono">{holder.id}</td>
                <td>
                  <%!-- Struck through only when Apply changes it: an unticked step keeps its value. --%>
                  <span class={
                    MapSet.member?(@ticked, holder.id) && "line-through decoration-gray-400"
                  }>
                    {step_text(holder.node, holder.keys)}
                  </span>
                  <span :if={not holder.ticked} class="text-xs text-gray-500 dark:text-gray-300">
                    (its own)
                  </span>
                </td>
                <td id={"#{@id}-becomes-#{holder.id}"}>
                  <%= if MapSet.member?(@ticked, holder.id) do %>
                    {new_text(@item, holder.keys)}
                  <% else %>
                    <span class="text-gray-500 dark:text-gray-300">stays</span>
                  <% end %>
                </td>
              </tr>
            </tbody>
          </table>
        </form>
        <div id={"#{@id}-tests"} class="mt-3 text-sm text-gray-600 dark:text-gray-300">
          <p :if={@tests == []}>This pipeline has no tests.</p>
          <p :if={@tests != []}>
            Its tests, which see the steps' new On error and timeout once saved: {Enum.join(
              @tests,
              ", "
            )}.
          </p>
        </div>
      </:body>
      <:actions>
        <button
          type="button"
          id={"#{@id}-cancel"}
          phx-click="step_defaults_cancel"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary"
        >
          Cancel
        </button>
        <button
          type="button"
          id={"#{@id}-apply"}
          phx-click="step_defaults_apply"
          phx-target={@myself}
          disabled={@count == 0}
          class="alternera-btn alternera-btn-primary"
        >
          Apply to {@count} {steps(@count)}
        </button>
      </:actions>
    </.alternera_modal>
    """
  end

  defp defaults_text(defaults) when defaults == %{}, do: "the plugin's own On error and timeout"

  defp defaults_text(defaults) do
    [
      Map.get(defaults, "on_error") && "On error #{policy_text(defaults["on_error"])}",
      Map.get(defaults, "timeout_ms") && "a #{defaults["timeout_ms"]} ms timeout"
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(" and ")
  end

  defp step_text(node, keys), do: Enum.map_join(keys, ", ", &key_text(&1, step_value(node, &1)))

  defp new_text(item, keys), do: Enum.map_join(keys, ", ", &key_text(&1, new_value(item, &1)))

  defp step_value(node, "on_error"), do: Step.policy(node)
  defp step_value(node, key), do: StepDefaults.node_value(node, key)

  defp key_text("on_error", policy), do: "On error #{policy_text(policy)}"
  defp key_text("timeout_ms", nil), do: "default timeout"
  defp key_text("timeout_ms", ms), do: "timeout #{ms} ms"

  defp policy_text("continue"), do: "Continue"
  defp policy_text(_fail), do: "Fail"
end
