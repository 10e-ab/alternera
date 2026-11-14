defmodule AlterneraProxyWeb.PipelinesLive.FlowAddPanel do
  @moduledoc """
  The step picker in the flow's details (`FlowComponents`), opened by a
  **+** on the canvas in edit mode (`FlowEditing.pick_place/3`): the
  plugins that may stand at that place (`FlowEditing.offered_plugins/2`),
  first Continue and Upstream where the response's source may stand
  (`FlowEditing.offered_pivots/2`, worked out when the place is picked),
  narrowed by a filter on their names and descriptions, the steps that
  open the rest of the exchange where they may stand (`ExchangePairs`),
  then the containers. A pick adds it there (`flow_add`) and opens its details.
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]

  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxyWeb.PipelinesLive.ExchangePairs
  alias AlterneraProxyWeb.PipelinesLive.FlowEditing
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.GuardText

  @containers [
    {"choice", "Choice", "Runs the first branch whose conditions hold, else Otherwise."},
    {"try", "Try", "Runs its steps; an error inside runs the first catch that matches."},
    {"cache", "Cache",
     "Runs its steps on a miss and keeps what they did; on a hit replays it without running them."}
  ]

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil

  def panel(assigns) do
    %{list: list} = selected = assigns.flow.selected
    filter = selected |> Map.get(:filter, "") |> String.downcase() |> String.trim()

    {side, plugins, pivots} =
      case FlowEditing.place(assigns.flow, list) do
        {:ok, side} ->
          {side, FlowEditing.offered_plugins(side, list), Map.get(selected, :pivots, [])}

        {:error, _gone} ->
          {nil, [], []}
      end

    in_before? = before?(list)
    {openers, plugins} = Enum.split_with(plugins, &ExchangePairs.opener?(StepKinds.meta(&1).id))

    plugins =
      plugins
      |> Enum.map(
        &{StepKinds.meta(&1).id, StepKinds.meta(&1).name, StepKinds.meta(&1).description}
      )
      |> Enum.filter(&matches?(&1, filter))

    openers =
      openers
      |> Enum.map(
        &{StepKinds.meta(&1).id, ExchangePairs.opener_label(&1), StepKinds.meta(&1).description}
      )
      |> Enum.filter(&matches?(&1, filter))

    assigns =
      assign(assigns,
        side: side,
        plugins: plugins,
        pivots: Enum.filter(Enum.map(pivots, &pivot_entry/1), &matches?(&1, filter)),
        openers: openers,
        containers: Enum.filter(containers(in_before?), &matches?(&1, filter)),
        filter: Map.get(selected, :filter, ""),
        where: where(list)
      )

    ~H"""
    <aside id={"#{@id}-details"} class="alternera-flow-details" aria-label="Add a step">
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">Add a step</h2>
          <p class="truncate text-xs text-gray-500 dark:text-gray-400">{@where}</p>
        </div>
        <.help_link topic={:pipeline_flow} />
        <button
          type="button"
          id={"#{@id}-details-close"}
          phx-click="close_node"
          phx-target={@target}
          class="alternera-icon-btn shrink-0"
          aria-label="Close the step picker"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <div class="min-h-0 flex-1 space-y-3 overflow-y-auto px-4 py-3 text-sm">
        <%= if @side do %>
          <form id={"#{@id}-add-filter"} phx-change="flow_add_filter" phx-target={@target}>
            <input
              type="search"
              name="filter"
              value={@filter}
              placeholder="Filter by name or description"
              aria-label="Filter the plugins"
              phx-debounce="150"
              autocomplete="off"
              class="alternera-input-sm w-full"
            />
          </form>
          <section :if={@pivots != []} id={"#{@id}-add-pivots"}>
            <h3 class="alternera-flow-details-heading">Response source</h3>
            <p class="mb-1 text-xs text-gray-500 dark:text-gray-400">
              Stands alone in Implementation; or add the pipeline's own steps to make the response.
            </p>
            <ul class="space-y-1">
              <li :for={{plugin_id, name, description} <- @pivots}>
                <.pick
                  id={@id}
                  picked={plugin_id}
                  name={name}
                  description={description}
                  target={@target}
                />
              </li>
            </ul>
          </section>
          <section id={"#{@id}-add-plugins"}>
            <h3 class="alternera-flow-details-heading">Steps</h3>
            <p :if={@plugins == []} class="text-xs text-gray-500 dark:text-gray-400">
              No plugin matches.
            </p>
            <ul class="space-y-1">
              <li :for={{plugin_id, name, description} <- @plugins}>
                <.pick
                  id={@id}
                  picked={plugin_id}
                  name={name}
                  description={description}
                  target={@target}
                />
              </li>
            </ul>
          </section>
          <section :if={@openers != []} id={"#{@id}-add-openers"}>
            <h3 class="alternera-flow-details-heading">The rest of the exchange</h3>
            <p class="mb-1 text-xs text-gray-500 dark:text-gray-400">
              Holds from here until its Close, which comes with it into After.
            </p>
            <ul class="space-y-1">
              <li :for={{plugin_id, name, description} <- @openers}>
                <.pick
                  id={@id}
                  picked={plugin_id}
                  name={name}
                  description={description}
                  target={@target}
                />
              </li>
            </ul>
          </section>
          <section :if={@containers != []} id={"#{@id}-add-containers"}>
            <h3 class="alternera-flow-details-heading">Containers</h3>
            <ul class="space-y-1">
              <li :for={{type, name, description} <- @containers}>
                <.pick
                  id={@id}
                  picked={"container:" <> type}
                  name={name}
                  description={description}
                  target={@target}
                />
              </li>
            </ul>
          </section>
        <% else %>
          <p id={"#{@id}-add-gone"} class="text-xs text-gray-500 dark:text-gray-400">
            Nothing can be added at this place any more.
          </p>
        <% end %>
      </div>
    </aside>
    """
  end

  attr :id, :string, required: true
  attr :picked, :string, required: true
  attr :name, :string, required: true
  attr :description, :string, default: nil
  attr :target, :any, required: true

  defp pick(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@id}-add-#{String.replace(@picked, ":", "-")}"}
      phx-click="flow_add"
      phx-value-picked={@picked}
      phx-target={@target}
      class="w-full rounded-md border border-gray-200 px-2.5 py-1.5 text-left hover:border-blue-400 hover:bg-gray-50 dark:border-gray-700 dark:hover:border-blue-500 dark:hover:bg-gray-700/60"
    >
      <span class="block text-xs font-semibold text-gray-900 dark:text-white">{@name}</span>
      <span
        :if={@description}
        title={@description}
        class="line-clamp-2 text-[11px] leading-snug text-gray-600 dark:text-gray-300"
      >
        {@description}
      </span>
    </button>
    """
  end

  defp pivot_entry(id) do
    {:ok, plugin} = StepKinds.fetch(id)
    meta = StepKinds.meta(plugin)
    {id, meta.name, meta.description}
  end

  # The containers after the plugins: Choice, Try, Cache, then the guards,
  # which in Before say how they differ from the opener steps.
  defp containers(in_before?),
    do:
      @containers ++
        Enum.map(
          [:throttle, :circuit_breaker],
          &{Atom.to_string(&1), guard_label(&1, in_before?), GuardText.description(&1)}
        )

  defp guard_label(kind, true), do: "#{GuardText.name(kind)}: around steps"
  defp guard_label(kind, false), do: GuardText.name(kind)

  defp before?(list) do
    {_scope, local} = FlowState.split_scope(list)
    local |> String.split("/") |> hd() == "before"
  end

  defp matches?(_entry, ""), do: true

  defp matches?({_id, name, description}, filter),
    do:
      String.contains?(String.downcase(name), filter) or
        String.contains?(String.downcase(description || ""), filter)

  # Where the place is, in words: its section, and inside a container.
  defp where(list) do
    section =
      case list |> String.split("/") |> hd() do
        "before" -> "Before · request"
        "implementation" -> "Implementation"
        "after" -> "After · response"
        _on_error -> "On error"
      end

    if String.contains?(list, "/"), do: "#{section}, inside a container", else: section
  end
end
