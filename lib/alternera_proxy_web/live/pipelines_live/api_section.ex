defmodule AlterneraProxyWeb.PipelinesLive.ApiSection do
  @moduledoc """
  A saved pipeline's **API** section: where it stands against the tenant's
  API definitions (`ApiDefinitions.PipelineStatus`), one line per
  definition whose hosts and base path it answers. Drawn under the
  pipeline's card on the flow canvas (`FlowComponents`) and in the
  pipeline editor's Details column (`Editor.DetailsColumn`), so every
  layout of the flow, and the editor's own Workbench tab, shows it.

  Per definition:

    * the pipeline implements operations: each operation with its drift
      (In step, or Drift and how many facts differ);
    * it wraps operations another pipeline answers: those operations;
    * no operation reaches it and it can be added: **Add to …**, which
      opens the definition's tab (`Workbench.ApiDefinitionItem`) and hands
      it the pipeline (`{:add_pipeline, id}`), putting the operations into
      the document unsaved;
    * it cannot be added: why.

  No definition at all offers **Generate one…**, the APIs tab's Generate
  dialog with the pipeline's host (`ApiDefinitionsTab`, the
  `generate_host` URL parameter).

  The definitions open in the Workbench, so the definition links and Add
  are drawn only with the Workbench on; Add and Generate only for a user
  who may write (`can_write`).

  The status runs a drift report per covering definition, so it is read
  when the component first gets the pipeline, again when the saved
  pipeline changes (its id or `updated_at`), and on Refresh; it reads the
  pipeline as saved, so a draft's changes are not in it, as they are not
  in the drift report.
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.PipelineStatus
  alias AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem

  @log "[PipelinesLive.ApiSection]"

  @impl true
  def mount(socket), do: {:ok, assign(socket, entries: [], read_for: nil, class: nil)}

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign(:workbench?, Workbench.enabled?())

    pipeline = socket.assigns.pipeline
    read_for = {pipeline.id, Map.get(pipeline, :updated_at)}

    if socket.assigns.read_for == read_for do
      {:ok, socket}
    else
      {:ok, socket |> assign(:read_for, read_for) |> read_entries()}
    end
  end

  defp read_entries(socket) do
    %{pipeline: pipeline, tenant_id: tenant_id, current_user: user} = socket.assigns
    assign(socket, :entries, PipelineStatus.of(pipeline, tenant_id, user))
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, read_entries(socket)}

  def handle_event("add", %{"id" => id}, socket) do
    %{tenant_id: tenant_id, pipeline: pipeline, can_write: can_write} = socket.assigns

    case Enum.find(socket.assigns.entries, &(&1.id == id)) do
      %{state: :addable} when can_write ->
        key = ApiDefinitionItem.key(tenant_id, id)

        with :ok <- Workbench.open(socket, key),
             :ok <- Workbench.send_item(socket, key, {:add_pipeline, pipeline.id}) do
          {:noreply, socket}
        else
          {:error, error} ->
            Logger.error(
              "#{@log} pipeline #{pipeline.id} not added to API definition #{id}: " <>
                "no Workbench (#{inspect(error)})"
            )

            {:noreply,
             NotificationHelpers.notify_error(socket, "The API definition could not be opened")}
        end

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
    <div id={@prefix <> "-api"} class={["alternera-flow-called-by", @class]}>
      <div class="flex items-center justify-between gap-2">
        <span class="alternera-flow-sheet-label">
          <.icon name="hero-document-text" class="h-3 w-3" /> API
        </span>
        <button
          type="button"
          id={@prefix <> "-api-refresh"}
          phx-click="refresh"
          phx-target={@myself}
          title="Read the API definitions again"
          aria-label="Read the API definitions again"
          class="alternera-icon-btn"
        >
          <.icon name="hero-arrow-path" class="h-3 w-3" />
        </button>
      </div>
      <div
        :if={@entries == []}
        id={@prefix <> "-api-none"}
        class="flex items-center justify-between gap-2 text-gray-500 dark:text-gray-400"
      >
        <span>No API definition covers this host and path</span>
        <.link
          :if={@can_write}
          id={@prefix <> "-api-new-definition"}
          navigate={~p"/pipelines?#{[pipelines_tab: "apis", generate_host: @pipeline.host_pattern]}"}
          class="shrink-0 text-blue-600 hover:underline dark:text-blue-400"
        >
          Generate one…
        </.link>
      </div>
      <div :for={entry <- @entries} id={@prefix <> "-api-entry-#{entry.id}"}>
        <%= case entry.state do %>
          <% :implements -> %>
            <.definition_name
              prefix={@prefix}
              entry={entry}
              tenant_id={@tenant_id}
              workbench?={@workbench?}
            />
            <div
              :for={operation <- entry.operations}
              id={@prefix <> "-api-op-#{entry.id}-#{operation_slug(operation.key)}"}
              class="flex items-center gap-2 pl-2"
            >
              <span class="min-w-0 flex-1 truncate font-mono text-gray-700 dark:text-gray-200">
                {operation.key}
              </span>
              <.alternera_badge
                id={@prefix <> "-api-drift-#{entry.id}-#{operation_slug(operation.key)}"}
                color={if(operation.drift?, do: "orange", else: "sky")}
                class="shrink-0"
              >
                {drift_label(operation)}
              </.alternera_badge>
            </div>
          <% :wraps -> %>
            <div id={@prefix <> "-api-wraps-#{entry.id}"}>
              <.definition_name
                prefix={@prefix}
                entry={entry}
                tenant_id={@tenant_id}
                workbench?={@workbench?}
              />
              <div
                :for={operation <- entry.operations}
                id={@prefix <> "-api-op-#{entry.id}-#{operation_slug(operation.key)}"}
                class="flex items-center gap-2 pl-2"
              >
                <span class="min-w-0 flex-1 truncate font-mono text-gray-700 dark:text-gray-200">
                  {operation.key}
                </span>
                <.alternera_badge
                  color="gray"
                  class="shrink-0"
                  title="Another pipeline answers it; this one runs around it"
                >
                  Wraps
                </.alternera_badge>
              </div>
            </div>
          <% :addable -> %>
            <div
              id={@prefix <> "-api-addable-#{entry.id}"}
              class="flex items-center justify-between gap-2"
            >
              <span class="min-w-0 truncate text-gray-700 dark:text-gray-200">
                Not in
                <.definition_name
                  prefix={@prefix}
                  entry={entry}
                  tenant_id={@tenant_id}
                  workbench?={@workbench?}
                />
              </span>
              <button
                :if={@can_write and @workbench?}
                type="button"
                id={@prefix <> "-api-add-#{entry.id}"}
                phx-click="add"
                phx-value-id={entry.id}
                phx-target={@myself}
                class="alternera-btn alternera-btn-secondary alternera-btn-xs shrink-0"
              >
                <.icon name="hero-plus" class="h-3 w-3 mr-1" /> Add to {entry.name}
              </button>
            </div>
          <% {:skip, reason} -> %>
            <div id={@prefix <> "-api-skip-#{entry.id}"} class="text-gray-500 dark:text-gray-400">
              <span class="font-medium text-gray-700 dark:text-gray-200">{entry.name}</span>: {reason}
            </div>
        <% end %>
      </div>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :entry, :map, required: true
  attr :tenant_id, :string, required: true
  attr :workbench?, :boolean, required: true

  # The definition's name: with the Workbench on, a button that opens its
  # tab (the `Workbench` hook catches `data-workbench-open` on the page and
  # in the Workbench alike); without it, the name alone.
  defp definition_name(assigns) do
    ~H"""
    <%= if @workbench? do %>
      <button
        type="button"
        id={@prefix <> "-api-open-#{@entry.id}"}
        data-workbench-open={ApiDefinitionItem.key(@tenant_id, @entry.id)}
        title={"Open the API definition #{@entry.name}"}
        class="font-medium text-blue-600 hover:underline dark:text-blue-400"
      >
        {@entry.name}
      </button>
    <% else %>
      <span class="font-medium text-gray-700 dark:text-gray-200">{@entry.name}</span>
    <% end %>
    """
  end

  defp drift_label(%{drift?: false}), do: "In step"
  defp drift_label(%{differing: 0}), do: "Drift"
  defp drift_label(%{differing: 1}), do: "Drift · 1 fact"
  defp drift_label(%{differing: n}), do: "Drift · #{n} facts"

  # An operation key ("GET /orders/{id}") as a DOM id part.
  defp operation_slug(key),
    do: key |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
end
