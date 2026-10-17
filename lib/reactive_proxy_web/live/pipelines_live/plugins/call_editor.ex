defmodule ReactiveProxyWeb.PipelinesLive.Plugins.CallEditor do
  @moduledoc """
  Editor for a Call step's settings (`ReactiveProxy.Plugins.Call`), mounted
  by the pipeline editor once per step: **Pipeline**, a select of the
  tenant's other pipelines by name, stored as `pipeline_id` (the id, so
  renaming the callee does not break the call).

  When the chosen pipeline calls this one back, directly or through the
  pipelines it calls, or is this pipeline itself, a note says so
  (`<prefix>-cycle`): cycles are allowed, and a request that loops fails
  with `depth_exceeded` once calls nest `Runner.max_call_depth/0` deep. A
  stored call to a pipeline the list does not have (deleted, or not
  readable) is shown as its id, and save refuses it.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `read_only`, `pipelines` (`%{id, name}` of the
  tenant's other pipelines), `pipeline_id` (this pipeline's, nil when new),
  `calls_back` (the ids of the pipelines that call this one back) and
  `notify`. The choice goes to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxyWeb.PipelinesLive.Editor

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:editing_in, fn -> nil end)
     |> assign_new(:pipelines, fn -> [] end)
     |> assign_new(:pipeline_id, fn -> nil end)
     |> assign_new(:calls_back, fn -> MapSet.new() end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "CallEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", params, socket) do
    name = "#{socket.assigns.prefix}-pipeline"

    case Map.get(params, name) do
      id when is_binary(id) ->
        settings = if id == "", do: %{}, else: %{"pipeline_id" => id}

        if settings == current(socket.assigns.settings) do
          {:noreply, socket}
        else
          Editor.notify_step_settings_changed(socket.assigns, settings)
          {:noreply, assign(socket, :settings, settings)}
        end

      _ ->
        Logger.warning("CallEditor ignored a change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("CallEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp current(settings) when is_map(settings) do
    case Map.get(settings, "pipeline_id", Map.get(settings, :pipeline_id)) do
      id when is_binary(id) and id != "" -> %{"pipeline_id" => id}
      _ -> %{}
    end
  end

  defp current(_settings), do: %{}

  @impl true
  def render(assigns) do
    selected = Map.get(current(assigns.settings), "pipeline_id")
    known? = Enum.any?(assigns.pipelines, &(&1.id == selected))

    cycle? =
      is_binary(selected) and
        (selected == assigns.pipeline_id or MapSet.member?(assigns.calls_back, selected))

    assigns =
      assign(assigns,
        selected: selected,
        known?: known?,
        cycle?: cycle?,
        max_depth: Runner.max_call_depth()
      )

    ~H"""
    <div id={@id} data-step-editor="call" class="group/code">
      <Editor.section_toggle id={@id} editing={@editing_in}>Configuration</Editor.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-2 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Runs the chosen pipeline's steps on this exchange, on the side this step stands on. A called pipeline holds no Continue or Upstream step. Its host pattern, conditions and priority do not apply to the call; its failures are this step's.
        </p>
        <div>
          <label
            for={"#{@prefix}-pipeline"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Pipeline
          </label>
          <select
            id={"#{@prefix}-pipeline"}
            name={"#{@prefix}-pipeline"}
            phx-change="change"
            phx-target={@myself}
            class="mt-1 w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          >
            <option value="" selected={is_nil(@selected)}>Choose a pipeline...</option>
            <option
              :for={pipeline <- @pipelines}
              value={pipeline.id}
              selected={pipeline.id == @selected}
            >
              {pipeline.name}
            </option>
            <option
              :if={@selected && not @known? && @selected == @pipeline_id}
              value={@selected}
              selected
            >
              This pipeline
            </option>
            <option
              :if={@selected && not @known? && @selected != @pipeline_id}
              value={@selected}
              selected
            >
              Unknown pipeline {@selected}
            </option>
          </select>
        </div>
        <p
          :if={@pipelines == [] and is_nil(@selected)}
          id={"#{@prefix}-no-pipelines"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          The tenant has no other pipeline to call.
        </p>
        <p
          :if={@cycle?}
          id={"#{@prefix}-cycle"}
          role="note"
          class="flex items-start gap-1 text-xs text-amber-700 dark:text-amber-300"
        >
          <.icon name="hero-arrow-path-rounded-square" class="mt-px h-3.5 w-3.5 shrink-0" />
          <span>
            Calls back into this pipeline, directly or through the pipelines it calls. Cycles are allowed; a request that keeps looping fails with depth_exceeded once calls nest {@max_depth} deep.
          </span>
        </p>
      </div>
    </div>
    """
  end
end
