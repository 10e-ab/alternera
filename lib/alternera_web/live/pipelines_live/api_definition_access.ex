defmodule AlterneraWeb.PipelinesLive.ApiDefinitionAccess do
  @moduledoc """
  An API's Access section, in its opened row on the APIs tab: whether the
  proxy checks every request to it (`ApiDefinition.access_check`), what
  each operation asks for (a grid of operations by scopes, written to the
  document as each operation's `security`), and who holds each scope
  (`scope_holders`: groups and clients, picked as in a pipeline's access
  block). `ApiDefinitions.Access` holds the rules; this only shows and
  writes them.

  Saved in one update of the definition with `expected_updated_at`, so a
  save made elsewhere since is refused rather than overwritten.
  """
  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions.Access
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields

  import AlterneraWeb.Components.EnabledSwitch, only: [enabled_switch: 1]

  @log "[ApiDefinitionAccess]"

  @impl true
  def update(assigns, socket) do
    definition = assigns.definition
    seen = socket.assigns[:definition]

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:can_write, assigns.can_write)
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:parent, assigns.parent)

    socket =
      if seen == nil or seen.id != definition.id or seen.updated_at != definition.updated_at do
        socket
        |> assign(:definition, definition)
        |> assign_new(:roster, fn ->
          AccessFields.roster(assigns.tenant_id, assigns.current_user)
        end)
        |> reset()
      else
        socket
      end

    {:ok, socket}
  end

  defp reset(socket) do
    definition = socket.assigns.definition
    grid = Access.grid(document(definition), definition.scope_holders || %{})

    socket
    |> assign(:grid, grid)
    |> assign(:scopes, grid.scopes)
    |> assign(:ticks, Map.new(grid.rows, &{&1.key, &1.ticked}))
    |> assign(:holders, definition.scope_holders || %{})
    |> assign(:access_check, definition.access_check == true)
    |> assign(:new_scope, "")
    |> assign(:error, nil)
    |> assign(:dirty?, false)
  end

  defp document(%{document: %{} = document}), do: document
  defp document(_definition), do: %{}

  @impl true
  def handle_event("change", %{"access" => params}, socket) do
    if socket.assigns.can_write do
      ticks =
        for row <- socket.assigns.grid.rows, into: %{} do
          posted = get_in(params, ["ticks", row.key]) || []
          {row.key, posted |> Enum.reject(&(&1 == "")) |> Enum.uniq() |> Enum.sort()}
        end

      holders =
        for scope <- socket.assigns.scopes, into: %{} do
          posted = get_in(params, ["holders", scope]) || %{}

          {scope,
           %{
             "groups" => AccessFields.parse_groups(Map.get(posted, "groups", [])),
             "clients" =>
               AccessFields.parse_ids(
                 Map.get(posted, "clients", []),
                 get_in(socket.assigns.holders, [scope, "clients"]) || []
               )
           }}
        end

      {:noreply,
       socket
       |> assign(:ticks, ticks)
       |> assign(:holders, holders)
       |> assign(:access_check, params["access_check"] == "true")
       |> assign(:new_scope, String.trim(params["new_scope"] || ""))
       |> assign(:dirty?, true)
       |> assign(:error, nil)}
    else
      Logger.warning("#{@log} change refused: the member may not write API definitions")
      {:noreply, socket}
    end
  end

  def handle_event("add_scope", _params, socket) do
    scope = socket.assigns.new_scope

    cond do
      scope == "" ->
        {:noreply, socket}

      scope in socket.assigns.scopes ->
        {:noreply, assign(socket, :new_scope, "")}

      match?({:error, _}, Access.normalize_holders(%{scope => %{"groups" => ["x"]}})) ->
        {:error, message} = Access.normalize_holders(%{scope => %{"groups" => ["x"]}})
        {:noreply, assign(socket, :error, "The scope " <> message)}

      true ->
        {:noreply,
         socket
         |> assign(:scopes, Enum.sort([scope | socket.assigns.scopes]))
         |> assign(:new_scope, "")
         |> assign(:dirty?, true)}
    end
  end

  def handle_event("discard", _params, socket), do: {:noreply, reset(socket)}

  def handle_event("save", _params, socket) do
    %{definition: definition, current_user: user, tenant_id: tenant_id} = socket.assigns

    if socket.assigns.can_write do
      attrs =
        %{
          access_check: socket.assigns.access_check,
          scope_holders: socket.assigns.holders,
          expected_updated_at: definition.updated_at
        }
        |> with_source(definition, socket.assigns.ticks, socket.assigns.grid)

      case ApiDefinition.update(definition, attrs, actor: user, tenant: tenant_id) do
        {:ok, saved} ->
          if socket.assigns.parent, do: send_update(socket.assigns.parent, reload: true)
          {:noreply, socket |> assign(:definition, saved) |> reset()}

        {:error, error} ->
          Logger.error(
            "#{@log} failed to save the access of API definition #{definition.id} of tenant " <>
              "#{tenant_id}: #{inspect(error)}"
          )

          {:noreply, assign(socket, :error, error_text(error))}
      end
    else
      Logger.warning("#{@log} save refused: the member may not write API definitions")
      {:noreply, socket}
    end
  end

  # The document's text with the grid written in, when a tick changed:
  # only the rows that changed, so every other operation's `security`
  # stays as written.
  defp with_source(attrs, definition, ticks, grid) do
    before = Map.new(grid.rows, &{&1.key, &1.ticked})
    changed = Map.reject(ticks, fn {key, scopes} -> Map.get(before, key) == scopes end)

    if changed == %{} do
      attrs
    else
      {source, _document} =
        Access.put_requirements_source(definition.source, document(definition), changed)

      Map.put(attrs, :source, source)
    end
  end

  defp error_text(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, " ", fn
      %{field: field, message: message} when is_atom(field) and not is_nil(field) ->
        "#{field_name(field)}: #{message}"

      error ->
        Exception.message(error)
    end)
  end

  defp error_text(error), do: "The access could not be saved: #{inspect(error)}"

  defp field_name(:scope_holders), do: "Who holds each scope"
  defp field_name(:expected_updated_at), do: "Saved elsewhere since you opened it"
  defp field_name(field), do: Phoenix.Naming.humanize(field)

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        disabled: not assigns.can_write,
        prefix: "pipelines-api-access-#{assigns.definition.id}"
      )

    ~H"""
    <section id={@prefix} class="space-y-3">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h4 class="font-medium text-gray-900 dark:text-white">
          <.icon name="hero-lock-closed" class="h-4 w-4 align-[-2px]" /> Access
        </h4>
      </div>

      <.form
        for={%{}}
        as={:access}
        id={@prefix <> "-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="space-y-3"
      >
        <.enabled_switch
          id={@prefix <> "-check"}
          name="access[access_check]"
          checked={@access_check}
          read_only={@disabled}
        >
          Check every request to this API
        </.enabled_switch>
        <p id={@prefix <> "-help"} class="text-xs text-gray-500 dark:text-gray-300">
          <%= if @access_check do %>
            Every request to its hosts under
            <span class="font-mono">{@definition.base_path || "/"}</span>
            must be one of the operations below, and its client must hold any one scope
            ticked on that row. Other paths are refused. A row with no tick is open to anyone.
            The API decides before any pipeline runs, so its pipelines' own access blocks
            step aside.
          <% else %>
            Off: requests to this API are not checked here, and each pipeline's own access
            block decides. The grid below is still written to the document.
          <% end %>
        </p>

        <div :if={@grid.rows == []} class="text-xs text-gray-500 dark:text-gray-300">
          The document has no operations<span :if={@access_check}>, so every request to the API is refused</span>.
        </div>

        <div :if={@grid.rows != []} class="overflow-x-auto">
          <table id={@prefix <> "-grid"} class="alternera-table alternera-table-compact text-xs">
            <thead>
              <tr>
                <th>Operation</th>
                <th :for={scope <- @scopes} class="text-center font-mono normal-case">{scope}</th>
                <th :if={Enum.any?(@grid.rows, &(&1.written != []))}>Also</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={{row, index} <- Enum.with_index(@grid.rows)} id={@prefix <> "-row-#{index}"}>
                <td class="whitespace-nowrap">
                  <input type="hidden" name={"access[ticks][#{row.key}][]"} value="" />
                  <span class="font-mono font-medium">{row.method}</span>
                  <span class="font-mono">{row.path}</span>
                  <span
                    :if={Map.get(@ticks, row.key, []) == [] and row.written == []}
                    class="ml-1 text-gray-500 dark:text-gray-300"
                  >
                    · open
                  </span>
                </td>
                <td :for={scope <- @scopes} class="text-center">
                  <input
                    type="checkbox"
                    id={@prefix <> "-tick-#{index}-#{scope}"}
                    name={"access[ticks][#{row.key}][]"}
                    value={scope}
                    checked={scope in Map.get(@ticks, row.key, [])}
                    disabled={@disabled}
                    aria-label={"#{row.method} #{row.path} with #{scope}"}
                    class="alternera-check"
                  />
                </td>
                <td
                  :if={Enum.any?(@grid.rows, &(&1.written != []))}
                  class="font-mono"
                  title="A requirement of another shape, kept as the document writes it"
                >
                  {Enum.join(row.written, " or ")}
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <div :if={not @disabled} class="flex flex-wrap items-center gap-2">
          <input
            type="text"
            id={@prefix <> "-new-scope"}
            name="access[new_scope]"
            value={@new_scope}
            autocomplete="off"
            placeholder="New scope, e.g. health:read"
            aria-label="New scope"
            phx-debounce="200"
            class="alternera-input-sm w-56 font-mono"
          />
          <.alternera_button
            id={@prefix <> "-add-scope"}
            type="button"
            variant="secondary"
            size="sm"
            phx-click="add_scope"
            phx-target={@myself}
          >
            <.icon name="hero-plus" class="mr-1 h-4 w-4" /> Scope
          </.alternera_button>
        </div>

        <div :if={@scopes != []} id={@prefix <> "-holders"} class="space-y-2">
          <h5 class="text-xs font-medium text-gray-700 dark:text-gray-300">
            Who holds each scope
          </h5>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            A client holds a scope when it, or one of its groups, is listed. A token's own
            scopes count as well.
          </p>
          <div
            :for={{scope, index} <- Enum.with_index(@scopes)}
            id={@prefix <> "-holder-#{index}"}
            class="grid gap-x-4 rounded border border-gray-200 p-2 dark:border-gray-700 md:grid-cols-[10rem_1fr_1fr]"
          >
            <div class="pt-3 font-mono text-xs text-gray-900 dark:text-white">{scope}</div>
            <AccessFields.picker
              id={@prefix <> "-holder-#{index}-groups"}
              name={"access[holders][#{scope}][groups][]"}
              field="groups"
              legend="Groups"
              noun="group"
              chosen={group_choice(@holders, scope, @roster).chosen}
              options={group_choice(@holders, scope, @roster).options}
              warnings={group_choice(@holders, scope, @roster).warnings}
              none="No group."
              addable
              disabled={@disabled}
              input_class="alternera-input-xs"
              hint=""
            />
            <AccessFields.picker
              id={@prefix <> "-holder-#{index}-clients"}
              name={"access[holders][#{scope}][clients][]"}
              field="clients"
              legend="Clients"
              noun="client"
              chosen={client_choice(@holders, scope, @roster).chosen}
              options={client_choice(@holders, scope, @roster).options}
              warnings={client_choice(@holders, scope, @roster).warnings}
              none="No client."
              disabled={@disabled}
              input_class="alternera-input-xs"
              hint=""
            />
          </div>
        </div>

        <.callout :if={@error} kind={:error} id={@prefix <> "-error"}>{@error}</.callout>

        <div :if={@dirty? and not @disabled} class="flex items-center gap-2">
          <.alternera_button id={@prefix <> "-save"} type="submit" size="sm">
            Save access
          </.alternera_button>
          <.alternera_button
            id={@prefix <> "-discard"}
            type="button"
            variant="secondary"
            size="sm"
            phx-click="discard"
            phx-target={@myself}
          >
            Discard
          </.alternera_button>
          <span class="text-xs text-gray-500 dark:text-gray-300">
            Without release control it is live on save; with it, the next release takes it.
          </span>
        </div>
      </.form>
    </section>
    """
  end

  defp group_choice(holders, scope, roster),
    do: AccessFields.group_choice(get_in(holders, [scope, "groups"]) || [], roster)

  defp client_choice(holders, scope, roster),
    do: AccessFields.client_choice(get_in(holders, [scope, "clients"]) || [], roster)
end
