defmodule AlterneraProxyWeb.PipelinesLive.ConfiguredByList do
  @moduledoc """
  Under a step's own editor, the Configuration steps of the tenant that set
  its plugin's settings (`Pipelines.ConfiguredBy`): which one fills a
  setting depends on the request, so every one that may is listed, with
  its pipeline's host and conditions and a link to it. A setting the step holds a value
  for keeps its own, which the row says. Read-only, and nothing when no
  Configuration step sets any of the plugin's settings. A setting the
  step's side never takes (`configurable_on`, `Plugin.configurable?/3`) is
  left out: a Configuration step that sets it for After fills no step in
  Before.
  """
  use AlterneraProxyWeb, :html

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Plugin
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph

  attr :id, :string, required: true
  attr :settings, :map, default: %{}, doc: "the step's settings as written"
  attr :plugin, :string, default: nil, doc: "the step's plugin id, to leave out the other side's"

  attr :entries, :list,
    required: true,
    doc: "`Pipelines.ConfiguredBy.for_plugin/3` for the step's plugin"

  def configured_by(assigns) do
    assigns =
      assign(assigns,
        rows: rows(assigns.entries, assigns.settings || %{}, assigns.plugin)
      )

    ~H"""
    <div :if={@rows != []} id={@id} data-configured-by class="mt-3">
      <p class="text-xs font-medium text-gray-600 dark:text-gray-300">
        Set by Configuration steps, for the requests they match
      </p>
      <.alternera_detail_list layout="rows" size="xs" class="mt-1">
        <:item
          :for={row <- @rows}
          label={row.label}
          label_class={if(row.label == row.key, do: "font-mono")}
          row_class="items-start"
        >
          <ul class="space-y-0.5" data-configured-key={row.key}>
            <li :for={entry <- row.entries}>
              <%= if entry.pipeline_id do %>
                <.link
                  navigate={FlowComponents.flow_path(to_string(entry.pipeline_id))}
                  data-workbench-open={FlowComponents.workbench_key(to_string(entry.pipeline_id))}
                  class="text-blue-600 dark:text-blue-400 hover:underline"
                >
                  {entry.pipeline}
                </.link>
              <% else %>
                <span class="text-gray-700 dark:text-gray-200">This pipeline</span>
              <% end %>
              <span :if={entry.pipeline_id} class="text-gray-500 dark:text-gray-300">
                · {entry.host_pattern || "any host"}
              </span>
              <span
                :if={entry.pipeline_id && entry.conditions != []}
                class="text-gray-500 dark:text-gray-300"
                title={FlowGraph.conditions_text(entry.conditions, :infinity)}
              >
                · when {FlowGraph.conditions_text(entry.conditions, 30)}
              </span>
              <span :if={entry.step} class="text-gray-500 dark:text-gray-300">
                · step <span class="font-mono">{entry.step}</span>
              </span>
            </li>
            <li :if={row.own?} class="text-gray-500 dark:text-gray-300">
              This step sets its own value, which wins.
            </li>
          </ul>
        </:item>
      </.alternera_detail_list>
    </div>
    """
  end

  defp rows(entries, settings, plugin) do
    module = module(plugin)
    takes? = takes(module, settings)

    for {key, list} <- entries, list != [], takes?.(key) do
      %{
        key: key,
        label: if(module, do: Plugin.field_label(module, key), else: key),
        entries: list,
        own?: not Plugin.empty_setting?(Map.get(settings, key))
      }
    end
  end

  defp module(plugin) when is_binary(plugin) do
    case PluginRegistry.fetch(plugin) do
      {:ok, module} -> module
      _none -> nil
    end
  end

  defp module(_plugin), do: nil

  # Whether the step takes `key` from a Configuration step on its side.
  defp takes(nil, _settings), do: fn _key -> true end
  defp takes(module, settings), do: &Plugin.configurable?(module, &1, settings)
end
