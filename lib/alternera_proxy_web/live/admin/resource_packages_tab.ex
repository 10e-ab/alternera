defmodule AlterneraProxyWeb.Admin.ResourcePackagesTab do
  @moduledoc """
  The Admin page's **Resource packages** page (spec 069, T039): resource
  packages that left the build while their data stayed in the database
  (`AlterneraProxy.Resources.Orphans`), each with its schema and its tables'
  row counts.

  **Drop** asks the super admin to type the package's id, then drops its
  schema for good (`Orphans.drop/3`, which checks the actor and the typed
  id again and logs the drop). The page sits behind `AdminLive`'s super
  admin check; the drop does not rely on it.
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  alias AlterneraProxy.Resources.Orphans

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       orphans: [],
       error: nil,
       confirming: nil,
       confirm_form: confirm_form(),
       result: nil
     )}
  end

  @impl true
  def update(%{current_user: user} = assigns, socket) do
    {:ok, socket |> assign(:id, assigns.id) |> assign(:current_user, user) |> load()}
  end

  defp load(socket) do
    case Orphans.list() do
      {:ok, orphans} ->
        assign(socket, orphans: orphans, error: nil)

      {:error, :repo_not_running} ->
        Logger.warning("Resource packages page: the resource repo is not running")
        assign(socket, orphans: [], error: :repo_not_running)

      {:error, error} ->
        Logger.error(
          "Resource packages page: could not list orphaned packages: #{inspect(error)}"
        )

        assign(socket, orphans: [], error: :failed)
    end
  end

  defp confirm_form(typed \\ ""), do: to_form(%{"typed" => typed}, as: :confirm)

  @impl true
  def handle_event("drop_package", %{"package" => package_id}, socket) do
    {:noreply, assign(socket, confirming: package_id, confirm_form: confirm_form(), result: nil)}
  end

  def handle_event("cancel_drop", _params, socket),
    do: {:noreply, assign(socket, confirming: nil, confirm_form: confirm_form())}

  def handle_event("typing", %{"confirm" => %{"typed" => typed}}, socket),
    do: {:noreply, assign(socket, :confirm_form, confirm_form(typed))}

  def handle_event("confirm_drop", %{"confirm" => %{"typed" => typed}}, socket) do
    package_id = socket.assigns.confirming

    case Orphans.drop(package_id, typed, socket.assigns.current_user) do
      :ok ->
        {:noreply,
         socket
         |> assign(
           confirming: nil,
           confirm_form: confirm_form(),
           result: {:success, "Dropped #{package_id} and its records."}
         )
         |> load()}

      {:error, reason} ->
        Logger.warning(
          "Resource packages page: drop of #{inspect(package_id)} refused: #{inspect(reason)}"
        )

        {:noreply,
         assign(socket,
           result: {:error, refusal(reason, package_id)},
           confirm_form: confirm_form(typed)
         )}
    end
  end

  defp refusal(:not_confirmed, package_id), do: "Type #{package_id} exactly to drop it."
  defp refusal(:forbidden, _package_id), do: "Only a super admin may drop a resource package."
  defp refusal(:not_orphaned, package_id), do: "#{package_id} is not an orphaned package."
  defp refusal(_reason, package_id), do: "#{package_id} could not be dropped; see the error log."

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.alternera_section
        title="Resource packages"
        description="Resource packages this build no longer holds whose records are still in the database. Rebuilding with the package brings them back; dropping one deletes them for good."
      >
        <:action><.help_link topic={:admin_resource_packages} /></:action>

        <.callout :if={@result} id="resource-packages-result" kind={elem(@result, 0)} class="mb-4">
          {elem(@result, 1)}
        </.callout>

        <%= cond do %>
          <% @error == :repo_not_running -> %>
            <.callout id="resource-packages-no-repo" kind={:info}>
              The resource database is not running on this node, so its packages cannot be listed.
            </.callout>
          <% @error == :failed -> %>
            <.callout id="resource-packages-error" kind={:error}>
              The orphaned packages could not be listed.
            </.callout>
          <% @orphans == [] -> %>
            <p id="resource-packages-empty" class="text-sm text-gray-500 dark:text-gray-300">
              No orphaned resource packages.
            </p>
          <% true -> %>
            <table id="resource-packages" class="alternera-table text-sm">
              <thead>
                <tr>
                  <th>Package</th>
                  <th>Schema</th>
                  <th>Tables</th>
                  <th class="text-right"><span class="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={orphan <- @orphans} id={"orphan-#{orphan.package_id}"}>
                  <td class="font-mono">{orphan.package_id}</td>
                  <td class="font-mono">{orphan.schema}</td>
                  <td>
                    <div :for={table <- orphan.tables} class="font-mono text-xs">
                      {table.name}: {table.rows} {if table.rows == 1, do: "row", else: "rows"}
                    </div>
                  </td>
                  <td class="text-right">
                    <button
                      type="button"
                      id={"orphan-drop-#{orphan.package_id}"}
                      phx-click="drop_package"
                      phx-value-package={orphan.package_id}
                      phx-target={@myself}
                      class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
                    >
                      Drop
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
        <% end %>
      </.alternera_section>

      <.alternera_modal
        :if={@confirming}
        id="resource-package-drop-modal"
        title={"Drop #{@confirming}"}
        on_cancel="cancel_drop"
        on_cancel_target={@myself}
        size="sm"
      >
        <:body>
          <.form
            for={@confirm_form}
            id="resource-package-drop-form"
            phx-change="typing"
            phx-submit="confirm_drop"
            phx-target={@myself}
            class="space-y-3"
          >
            <p class="text-sm text-gray-700 dark:text-gray-200">
              This deletes the schema <code>resources_{@confirming}</code>, its tables and every
              tenant's records in them. It cannot be undone. Type the package's id to confirm.
            </p>
            <.input
              field={@confirm_form[:typed]}
              type="text"
              label="Package id"
              autocomplete="off"
              control_size="sm"
            />
          </.form>
        </:body>
        <:actions>
          <.alternera_button variant="secondary" phx-click="cancel_drop" phx-target={@myself}>
            Cancel
          </.alternera_button>
          <.alternera_button
            id="resource-package-drop-confirm"
            type="submit"
            variant="danger"
            form="resource-package-drop-form"
            disabled={@confirm_form[:typed].value != @confirming}
          >
            Drop for good
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end
end
