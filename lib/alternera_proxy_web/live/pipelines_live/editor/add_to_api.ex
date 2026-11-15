defmodule AlterneraProxyWeb.PipelinesLive.Editor.AddToApi do
  @moduledoc """
  The pipeline editor's **API** menu, in a Workbench tab: the saved
  pipeline added to an API definition, or a new definition generated.

  It lists the tenant's API definitions whose hosts and base path the
  saved pipeline answers (`ApiDefinitions.Drift.under?/2`,
  `ApiDefinitions.BasePath.under?/2`), each with what adding it would do
  (`ApiDefinitions.AddPipeline.check/4`): one it can add opens the
  definition's tab (`Workbench.ApiDefinitionItem`) and hands it the
  pipeline (`{:add_pipeline, id}`), which puts the operations into the
  document unsaved; one it cannot says why. **Generate an API
  definition…** opens the APIs tab's Generate dialog with the pipeline's
  host (`ApiDefinitionsTab`, the `generate_host` URL parameter).

  The list is read each time the menu opens (a popover the server
  toggles), so a definition saved, created or deleted since is as it is
  now; it reads the pipeline as saved, so an unsaved draft's changes are
  not in it, as they are not in the drift report.
  """

  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.Components.ActionsMenu, only: [popover_panel: 1]

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.AddPipeline
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem

  @log "[PipelinesLive.Editor.AddToApi]"

  @impl true
  def mount(socket), do: {:ok, assign(socket, open: false, definitions: [])}

  @impl true
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  # The definitions the pipeline is under, `[%{id, name, check}]` by name.
  defp covering(pipeline, tenant_id, user) do
    case ApiDefinition.list_for_tenant(tenant_id, actor: user, tenant: tenant_id) do
      {:ok, definitions} ->
        contract = Contract.of(pipeline)

        for definition <- Enum.sort_by(definitions, & &1.name),
            {:ok, hosts} <- [ApiDefinitions.hosts(definition)],
            Drift.under?(pipeline, hosts) and BasePath.under?(pipeline, definition.base_path) do
          %{
            id: definition.id,
            name: definition.name,
            check:
              AddPipeline.check(
                definition.document,
                pipeline,
                contract,
                {hosts, definition.base_path}
              )
          }
        end

      {:error, error} ->
        Logger.error(
          "#{@log} the API definitions of tenant #{tenant_id} could not be read: #{inspect(error)}"
        )

        []
    end
  end

  @impl true
  def handle_event("toggle", _params, socket) do
    if socket.assigns.open do
      {:noreply, assign(socket, :open, false)}
    else
      %{pipeline: pipeline, tenant_id: tenant_id, current_user: user} = socket.assigns

      {:noreply, assign(socket, open: true, definitions: covering(pipeline, tenant_id, user))}
    end
  end

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, :open, false)}

  def handle_event("add", %{"id" => id}, socket) do
    %{tenant_id: tenant_id, pipeline: pipeline} = socket.assigns

    case Enum.find(socket.assigns.definitions, &(&1.id == id)) do
      %{check: {:ok, _additions}} ->
        key = ApiDefinitionItem.key(tenant_id, id)
        send(self(), {:workbench_open, key, tenant_id})
        send(self(), {:workbench_item, key, {:add_pipeline, pipeline.id}})
        {:noreply, assign(socket, :open, false)}

      other ->
        Logger.warning(
          "#{@log} pipeline #{pipeline.id} not added to API definition #{inspect(id)}: " <>
            inspect(other)
        )

        {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="relative">
      <button
        type="button"
        id={@dom_prefix <> "pipeline-editor-api"}
        phx-click="toggle"
        phx-target={@myself}
        aria-expanded={to_string(@open)}
        aria-haspopup="true"
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
      >
        <.icon name="hero-document-text" class="w-3.5 h-3.5 mr-1" /> API
      </button>
      <.popover_panel
        :if={@open}
        id={@dom_prefix <> "pipeline-editor-api-menu"}
        on_close={JS.push("close", target: @myself)}
        class="w-80 py-1 text-left"
      >
        <p
          :if={@definitions == []}
          id={@dom_prefix <> "pipeline-editor-api-none"}
          class="px-3 py-2 text-xs text-gray-500 dark:text-gray-300"
        >
          No API definition covers this pipeline's host and path.
        </p>
        <%= for definition <- @definitions do %>
          <%= case definition.check do %>
            <% {:ok, _additions} -> %>
              <button
                type="button"
                id={@dom_prefix <> "pipeline-editor-api-add-#{definition.id}"}
                phx-click="add"
                phx-value-id={definition.id}
                phx-target={@myself}
                class="alternera-menu-item"
              >
                <.icon name="hero-plus" class="w-4 h-4 mr-2" />
                <span>Add to {definition.name}</span>
              </button>
            <% {:skip, reason} -> %>
              <div
                id={@dom_prefix <> "pipeline-editor-api-skip-#{definition.id}"}
                class="px-3 py-2 text-xs text-gray-500 dark:text-gray-300"
              >
                <span class="font-medium text-gray-700 dark:text-gray-200">{definition.name}</span>: {reason}
              </div>
          <% end %>
        <% end %>
        <div class="my-1 border-t border-gray-200 dark:border-gray-700"></div>
        <.link
          id={@dom_prefix <> "pipeline-editor-api-generate"}
          navigate={~p"/pipelines?#{[pipelines_tab: "apis", generate_host: @pipeline.host_pattern]}"}
          class="alternera-menu-item"
        >
          <.icon name="hero-sparkles" class="w-4 h-4 mr-2" />
          <span>Generate an API definition…</span>
        </.link>
      </.popover_panel>
    </div>
    """
  end
end
