defmodule AlterneraWeb.TenantShow.EnvironmentsTab do
  @moduledoc """
  LiveComponent for the tenant's environments (Development, Staging, …):
  the list in the tenant's order, New environment, Edit, Delete, and Move
  up / Move down, which set the order through `Environment.reorder/2`.

  The list is not paginated: an order split across pages reads wrong, and a
  tenant keeps few environments.

  License gating: while the `:environments` licensed feature is off the
  parent hides the page. Creating, changing and reordering check the gate
  here as well, for a licence that lapses under an open page; deleting does
  not, as `Environment`'s policies let it through so a lapsed tenant can
  always remove one. Who may write is the resource's policies' call
  (tenant_admin and test_admin); a refusal shows as an error.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.AlterneraEmptyState
  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Testing.Environment

  @default_color "#6B7280"

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:environments, [])
      |> assign(:show_environment_modal, false)
      |> assign(:editing_environment, nil)
      |> assign(:environment_form, blank_form())
      |> assign(:environment_form_error, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user}, socket) do
    tenant_changed? = Map.get(socket.assigns, :tenant_id) != tenant.id

    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:tenant_id, tenant.id)
      |> assign(:current_user, current_user)
      |> assign(:licensed, Alternera.Licensing.feature_enabled?(:environments))

    socket = if tenant_changed?, do: load_environments(socket), else: socket

    {:ok, socket}
  end

  @impl true
  def handle_event("show_create_environment_modal", _params, socket) do
    guard_licensed(socket, fn ->
      socket =
        socket
        |> assign(:show_environment_modal, true)
        |> assign(:editing_environment, nil)
        |> assign(:environment_form, blank_form())
        |> assign(:environment_form_error, nil)

      {:noreply, socket}
    end)
  end

  def handle_event("edit_environment", %{"id" => env_id}, socket) do
    guard_licensed(socket, fn ->
      case Ash.get(Environment, env_id, read_opts(socket)) do
        {:ok, env} ->
          socket =
            socket
            |> assign(:show_environment_modal, true)
            |> assign(:editing_environment, env)
            |> assign(:environment_form, %{
              "name" => env.name || "",
              "description" => env.description || "",
              "color" => env.color || @default_color
            })
            |> assign(:environment_form_error, nil)

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to load environment #{env_id}: #{inspect(error)}")
          notify_parent({:error, "Environment not found"})
          {:noreply, socket}
      end
    end)
  end

  def handle_event("hide_environment_modal", _params, socket) do
    {:noreply, assign(socket, :show_environment_modal, false)}
  end

  def handle_event("update_environment_form", %{"environment_form" => params}, socket) do
    {:noreply, assign(socket, :environment_form, params)}
  end

  def handle_event("save_environment", %{"environment_form" => params}, socket) do
    guard_licensed(socket, fn ->
      case socket.assigns.editing_environment do
        nil -> create_environment(params, socket)
        env -> update_environment(env, params, socket)
      end
    end)
  end

  def handle_event("delete_environment", %{"id" => env_id}, socket) do
    delete_environment(env_id, socket)
  end

  def handle_event("move_environment", %{"id" => env_id, "direction" => direction}, socket)
      when direction in ["up", "down"] do
    guard_licensed(socket, fn -> move_environment(env_id, direction, socket) end)
  end

  # Private helpers

  defp create_environment(params, socket) do
    tenant_id = socket.assigns.tenant.id

    attrs = %{
      name: params["name"],
      description: params["description"],
      color: params["color"],
      tenant_id: tenant_id
    }

    case Environment
         |> Ash.Changeset.for_create(:create, attrs, read_opts(socket))
         |> Ash.create() do
      {:ok, _env} ->
        socket =
          socket
          |> assign(:show_environment_modal, false)
          |> load_environments()

        notify_parent({:success, "Environment created"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create environment for tenant #{tenant_id}: #{inspect(error)}")
        {:noreply, assign(socket, :environment_form_error, ErrorMessage.human(error))}
    end
  end

  defp update_environment(env, params, socket) do
    attrs = %{
      name: params["name"],
      description: params["description"],
      color: params["color"]
    }

    case env
         |> Ash.Changeset.for_update(:update, attrs, read_opts(socket))
         |> Ash.update() do
      {:ok, _env} ->
        socket =
          socket
          |> assign(:show_environment_modal, false)
          |> load_environments()

        notify_parent({:success, "Environment updated"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update environment #{env.id}: #{inspect(error)}")
        {:noreply, assign(socket, :environment_form_error, ErrorMessage.human(error))}
    end
  end

  defp delete_environment(env_id, socket) do
    case Ash.get(Environment, env_id, read_opts(socket)) do
      {:ok, env} ->
        case Ash.destroy(env, read_opts(socket)) do
          :ok ->
            notify_parent({:success, "Environment deleted"})
            {:noreply, load_environments(socket)}

          {:error, error} ->
            Logger.error("Failed to delete environment #{env_id}: #{inspect(error)}")
            notify_parent({:error, "Failed to delete environment"})
            {:noreply, socket}
        end

      {:error, error} ->
        Logger.warning("Environment not found #{env_id}: #{inspect(error)}")
        notify_parent({:error, "Environment not found"})
        {:noreply, socket}
    end
  end

  # Swaps the environment with its neighbour and sends the whole order:
  # `reorder` takes every id of the tenant. The list is read again first, so
  # the order sent is the stored one even if another page changed it.
  defp move_environment(env_id, direction, socket) do
    socket = load_environments(socket)
    ids = Enum.map(socket.assigns.environments, & &1.id)

    case swapped(ids, env_id, direction) do
      {:ok, new_ids} ->
        case Environment.reorder(new_ids, read_opts(socket)) do
          {:ok, _ids} ->
            {:noreply, load_environments(socket)}

          {:error, error} ->
            Logger.error(
              "Failed to reorder environments of tenant #{socket.assigns.tenant.id}: " <>
                inspect(error)
            )

            notify_parent({:error, "Failed to move environment: #{ErrorMessage.human(error)}"})
            {:noreply, socket}
        end

      :error ->
        # At an end already, or gone: the buttons at the ends are disabled,
        # so this is a stale page.
        Logger.warning("Cannot move environment #{env_id} #{direction}: not movable that way")
        {:noreply, socket}
    end
  end

  @doc false
  def swapped(ids, id, direction) do
    index = Enum.find_index(ids, &(&1 == id))
    other = if index, do: if(direction == "up", do: index - 1, else: index + 1)

    if index && other >= 0 && other < length(ids) do
      {:ok,
       ids
       |> List.replace_at(index, Enum.at(ids, other))
       |> List.replace_at(other, id)}
    else
      :error
    end
  end

  defp load_environments(socket) do
    tenant_id = socket.assigns.tenant.id

    case Environment.by_tenant(tenant_id, read_opts(socket)) do
      {:ok, environments} ->
        assign(socket, :environments, environments)

      {:error, error} ->
        Logger.error("Failed to load environments for tenant #{tenant_id}: #{inspect(error)}")
        assign(socket, :environments, [])
    end
  end

  defp guard_licensed(socket, fun) do
    if socket.assigns.licensed do
      fun.()
    else
      Logger.warning(
        "Refused environments write for tenant #{socket.assigns.tenant.id}: " <>
          ":environments feature not licensed"
      )

      notify_parent({:error, "Licensing does not cover environments for this installation"})
      {:noreply, socket}
    end
  end

  defp blank_form, do: %{"name" => "", "description" => "", "color" => @default_color}

  defp read_opts(socket),
    do: [tenant: socket.assigns.tenant.id, actor: socket.assigns.current_user]

  defp notify_parent(msg), do: send(self(), {:environments_tab_notify, msg})
end
