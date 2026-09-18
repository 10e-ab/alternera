defmodule ReactiveProxyWeb.TenantShow.VariablesTab do
  @moduledoc """
  LiveComponent for managing environments and variables in tenant page.
  Handles environments, global variables, and environment-specific variables.

  License gating: while the `:variables` licensed feature is off the parent
  hides the tab — unless the tenant still holds variables or environments.
  Those rows block deleting the tenant, and a move back to the free-tier
  default is never gated, so the tab then renders in a delete-only mode
  (`@licensed == false`): the lists and their delete buttons, a notice, and
  nothing else. Reading a variable stays licence-gated for a normal actor, so
  that mode loads its rows unauthorized — and therefore never selects a
  variable's `value`; keys and ids are all a delete needs. The destroy itself
  always runs as the real actor, so the role policy decides. Every create and
  edit handler checks the gate itself.
  """

  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.ReactiveEmptyState
  require Logger
  require Ash.Query

  alias ReactiveProxy.ErrorMessage
  alias ReactiveProxy.Testing.{Environment, Variable}
  alias ReactiveProxyWeb.Live.Shared.Pagination

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:environments_empty?, true)
      |> assign(:environments_list, [])
      |> Pagination.assign_page(:environments, [], 1)
      |> assign(:all_global_variables, [])
      |> assign(:global_variables, [])
      |> assign(:global_variables_page, 1)
      |> assign(:global_variables_total_pages, 1)
      |> assign(:global_variables_total_count, 0)
      |> assign(:all_env_variables, [])
      |> assign(:env_variables, [])
      |> assign(:env_variables_page, 1)
      |> assign(:env_variables_total_pages, 1)
      |> assign(:env_variables_total_count, 0)
      |> assign(:selected_env_id, nil)
      |> assign(:show_environment_modal, false)
      |> assign(:editing_environment, nil)
      |> assign(:environment_form, %{"name" => "", "description" => "", "color" => "#6B7280"})
      |> assign(:environment_form_error, nil)
      |> assign(:show_variable_modal, false)
      |> assign(:editing_variable, nil)
      |> assign(:variable_form, %{
        "key" => "",
        "value" => "",
        "description" => "",
        "is_secret" => "false",
        "is_global" => "false",
        "environment_id" => nil
      })
      |> assign(:variable_form_error, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = _assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:licensed, ReactiveProxy.Licensing.feature_enabled?(:variables))

    # Load environments and variables if not already loaded or if tenant changed
    socket =
      if socket.assigns[:environments_empty?] == true ||
           Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> load_environments_and_variables()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("select_env_tab", %{"id" => env_id}, socket) do
    env_variables = load_env_variables(socket, env_id)

    socket =
      socket
      |> assign(:selected_env_id, env_id)
      |> assign(:all_env_variables, env_variables)
      |> paginate_env_variables(1)

    {:noreply, socket}
  end

  def handle_event("environments_page", %{"page" => page}, socket) do
    {:noreply,
     Pagination.assign_page(
       socket,
       :environments,
       socket.assigns.environments_list,
       Pagination.parse_page(page)
     )}
  end

  def handle_event("global_variables_page", %{"page" => page}, socket) do
    {:noreply, paginate_global_variables(socket, Pagination.parse_page(page))}
  end

  def handle_event("env_variables_page", %{"page" => page}, socket) do
    {:noreply, paginate_env_variables(socket, Pagination.parse_page(page))}
  end

  # Environment modal handlers
  def handle_event("show_create_environment_modal", _params, socket) do
    guard_licensed(socket, fn ->
      socket =
        socket
        |> assign(:show_environment_modal, true)
        |> assign(:editing_environment, nil)
        |> assign(:environment_form, %{"name" => "", "description" => "", "color" => "#6B7280"})
        |> assign(:environment_form_error, nil)

      {:noreply, socket}
    end)
  end

  def handle_event("edit_environment", %{"id" => env_id}, socket) do
    guard_licensed(socket, fn ->
      tenant_id = socket.assigns.tenant.id

      case Ash.get(Environment, env_id, tenant: tenant_id, actor: socket.assigns.current_user) do
        {:ok, env} ->
          socket =
            socket
            |> assign(:show_environment_modal, true)
            |> assign(:editing_environment, env)
            |> assign(:environment_form, %{
              "name" => env.name || "",
              "description" => env.description || "",
              "color" => env.color || "#6B7280"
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
      tenant_id = socket.assigns.tenant.id

      case socket.assigns.editing_environment do
        nil ->
          create_environment(params, tenant_id, socket)

        env ->
          update_environment(env, params, tenant_id, socket)
      end
    end)
  end

  # The two deletes are not behind `guard_licensed/2`: deleting is the one
  # write that stays open after the licence lapses (see the moduledoc). The
  # row is looked up the way this mode reads, then destroyed as the real
  # actor so the role policy still decides.
  def handle_event("delete_environment", %{"id" => env_id}, socket) do
    tenant_id = socket.assigns.tenant.id
    current_user = socket.assigns.current_user

    case Ash.get(Environment, env_id, read_opts(socket)) do
      {:ok, env} ->
        case Ash.destroy(env, tenant: tenant_id, actor: current_user) do
          :ok ->
            environments = load_environments(socket)
            selected_env_id = if(environments != [], do: hd(environments).id, else: nil)

            env_variables =
              if selected_env_id,
                do: load_env_variables(socket, selected_env_id),
                else: []

            socket =
              socket
              |> assign(:environments_empty?, environments == [])
              |> assign(:environments_list, environments)
              |> Pagination.assign_page(:environments, environments, 1)
              |> assign(:selected_env_id, selected_env_id)
              |> assign(:all_env_variables, env_variables)
              |> paginate_env_variables(1)

            notify_parent({:success, "Environment deleted"})
            {:noreply, socket}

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

  # Variable modal handlers
  def handle_event("show_create_variable_modal", params, socket) do
    guard_licensed(socket, fn ->
      is_global = params["is-global"] == "true"
      environment_id = params["environment-id"]

      socket =
        socket
        |> assign(:show_variable_modal, true)
        |> assign(:editing_variable, nil)
        |> assign(:variable_form, %{
          "key" => "",
          "value" => "",
          "description" => "",
          "is_secret" => "false",
          "is_global" => to_string(is_global),
          "environment_id" => environment_id
        })
        |> assign(:variable_form_error, nil)

      {:noreply, socket}
    end)
  end

  def handle_event("edit_variable", %{"id" => var_id}, socket) do
    guard_licensed(socket, fn ->
      tenant_id = socket.assigns.tenant.id

      case Ash.get(Variable, var_id, tenant: tenant_id, actor: socket.assigns.current_user) do
        {:ok, var} ->
          socket =
            socket
            |> assign(:show_variable_modal, true)
            |> assign(:editing_variable, var)
            |> assign(:variable_form, %{
              "key" => var.key || "",
              "value" => if(var.is_secret, do: "", else: var.value || ""),
              "description" => var.description || "",
              "is_secret" => to_string(var.is_secret),
              "is_global" => to_string(var.is_global),
              "environment_id" => var.environment_id
            })
            |> assign(:variable_form_error, nil)

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to load variable #{var_id}: #{inspect(error)}")
          notify_parent({:error, "Variable not found"})
          {:noreply, socket}
      end
    end)
  end

  def handle_event("hide_variable_modal", _params, socket) do
    {:noreply, assign(socket, :show_variable_modal, false)}
  end

  def handle_event("update_variable_form", %{"variable_form" => params}, socket) do
    {:noreply, assign(socket, :variable_form, params)}
  end

  def handle_event("save_variable", %{"variable_form" => params}, socket) do
    guard_licensed(socket, fn ->
      tenant_id = socket.assigns.tenant.id
      is_secret = params["is_secret"] == "true"
      is_global = params["is_global"] == "true"
      environment_id = if is_global, do: nil, else: params["environment_id"]

      case socket.assigns.editing_variable do
        nil ->
          create_variable(params, is_secret, is_global, environment_id, tenant_id, socket)

        var ->
          update_variable(var, params, is_secret, is_global, environment_id, tenant_id, socket)
      end
    end)
  end

  def handle_event("delete_variable", %{"id" => var_id}, socket) do
    tenant_id = socket.assigns.tenant.id

    case Ash.get(Variable, var_id, read_opts(socket)) do
      {:ok, var} ->
        case Ash.destroy(var, tenant: tenant_id, actor: socket.assigns.current_user) do
          :ok ->
            socket = reload_variables(socket)
            notify_parent({:success, "Variable deleted"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to delete variable #{var_id}: #{inspect(error)}")
            notify_parent({:error, "Failed to delete variable"})
            {:noreply, socket}
        end

      {:error, error} ->
        Logger.warning("Variable not found #{var_id}: #{inspect(error)}")
        notify_parent({:error, "Variable not found"})
        {:noreply, socket}
    end
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:variables_tab_notify, msg})
  end

  defp guard_licensed(socket, fun) do
    if socket.assigns.licensed do
      fun.()
    else
      Logger.warning(
        "Refused variables write for tenant #{socket.assigns.tenant.id}: :variables feature not licensed"
      )

      notify_parent({:error, "Licensing does not cover variables for this installation"})

      {:noreply, socket}
    end
  end

  # Licensed, every read runs as the user. Delete-only mode cannot: reading a
  # variable is licence-gated for a normal actor, so the rows that must stay
  # deletable would come back empty. The tenant page only mounts for a tenant
  # admin or a super admin, and `variable_fields/1` keeps values out of it.
  defp read_opts(socket) do
    if socket.assigns.licensed do
      [tenant: socket.assigns.tenant.id, actor: socket.assigns.current_user]
    else
      [tenant: socket.assigns.tenant.id, authorize?: false]
    end
  end

  defp variable_fields(%{assigns: %{licensed: true}}),
    do: [:id, :key, :value, :description, :is_secret]

  defp variable_fields(_socket), do: [:id, :key, :description, :is_secret]

  defp create_environment(params, tenant_id, socket) do
    create_attrs = %{
      name: params["name"],
      description: params["description"],
      color: params["color"],
      tenant_id: tenant_id
    }

    case Environment
         |> Ash.Changeset.for_create(:create, create_attrs,
           tenant: tenant_id,
           actor: socket.assigns.current_user
         )
         |> Ash.create() do
      {:ok, _env} ->
        socket =
          socket
          |> assign(:show_environment_modal, false)
          |> load_environments_and_variables()

        notify_parent({:success, "Environment created"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create environment: #{inspect(error)}")
        {:noreply, assign(socket, :environment_form_error, format_ash_error(error))}
    end
  end

  defp update_environment(env, params, tenant_id, socket) do
    update_attrs = %{
      name: params["name"],
      description: params["description"],
      color: params["color"]
    }

    case env
         |> Ash.Changeset.for_update(:update, update_attrs,
           tenant: tenant_id,
           actor: socket.assigns.current_user
         )
         |> Ash.update() do
      {:ok, _updated_env} ->
        socket =
          socket
          |> assign(:show_environment_modal, false)
          |> load_environments_and_variables()

        notify_parent({:success, "Environment updated"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update environment #{env.id}: #{inspect(error)}")
        {:noreply, assign(socket, :environment_form_error, format_ash_error(error))}
    end
  end

  defp create_variable(params, is_secret, is_global, environment_id, tenant_id, socket) do
    create_attrs = %{
      key: params["key"],
      value: params["value"],
      description: params["description"],
      is_secret: is_secret,
      is_global: is_global,
      environment_id: environment_id,
      tenant_id: tenant_id
    }

    case Variable
         |> Ash.Changeset.for_create(:create, create_attrs,
           tenant: tenant_id,
           actor: socket.assigns.current_user
         )
         |> Ash.create() do
      {:ok, _var} ->
        socket =
          socket
          |> assign(:show_variable_modal, false)
          |> reload_variables()

        notify_parent({:success, "Variable created"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create variable: #{inspect(error)}")
        {:noreply, assign(socket, :variable_form_error, format_ash_error(error))}
    end
  end

  defp update_variable(var, params, is_secret, is_global, environment_id, tenant_id, socket) do
    # For secrets, only update value if a new value was provided
    update_attrs =
      if is_secret and params["value"] == "" do
        %{
          key: params["key"],
          description: params["description"],
          is_secret: is_secret,
          is_global: is_global,
          environment_id: environment_id
        }
      else
        %{
          key: params["key"],
          value: params["value"],
          description: params["description"],
          is_secret: is_secret,
          is_global: is_global,
          environment_id: environment_id
        }
      end

    case var
         |> Ash.Changeset.for_update(:update, update_attrs,
           tenant: tenant_id,
           actor: socket.assigns.current_user
         )
         |> Ash.update() do
      {:ok, _updated_var} ->
        socket =
          socket
          |> assign(:show_variable_modal, false)
          |> reload_variables()

        notify_parent({:success, "Variable updated"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update variable #{var.id}: #{inspect(error)}")
        {:noreply, assign(socket, :variable_form_error, format_ash_error(error))}
    end
  end

  defp reload_variables(socket) do
    global_variables = load_global_variables(socket)

    env_variables =
      if socket.assigns.selected_env_id,
        do: load_env_variables(socket, socket.assigns.selected_env_id),
        else: []

    socket
    |> assign(:all_global_variables, global_variables)
    |> paginate_global_variables(socket.assigns.global_variables_page)
    |> assign(:all_env_variables, env_variables)
    |> paginate_env_variables(socket.assigns.env_variables_page)
  end

  defp load_environments_and_variables(socket) do
    environments = load_environments(socket)
    global_variables = load_global_variables(socket)

    # Select first environment if any exist
    selected_env_id =
      case environments do
        [first | _] -> first.id
        _ -> nil
      end

    env_variables =
      if selected_env_id,
        do: load_env_variables(socket, selected_env_id),
        else: []

    socket
    |> assign(:environments_empty?, environments == [])
    |> assign(:environments_list, environments)
    |> Pagination.assign_page(:environments, environments, 1)
    |> assign(:all_global_variables, global_variables)
    |> paginate_global_variables(1)
    |> assign(:all_env_variables, env_variables)
    |> paginate_env_variables(1)
    |> assign(:selected_env_id, selected_env_id)
  end

  defp load_environments(socket) do
    tenant_id = socket.assigns.tenant.id

    # Only select fields needed for display
    query =
      Environment
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.Query.sort(name: :asc)
      |> Ash.Query.select([:id, :name, :description, :color])

    case Ash.read(query, read_opts(socket)) do
      {:ok, environments} ->
        environments

      {:error, error} ->
        Logger.warning("Failed to load environments for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  defp load_global_variables(socket) do
    tenant_id = socket.assigns.tenant.id

    # Only select fields needed for display, filter by is_global
    query =
      Variable
      |> Ash.Query.filter(tenant_id == ^tenant_id and is_global == true)
      |> Ash.Query.sort(key: :asc)
      |> Ash.Query.select(variable_fields(socket))

    case Ash.read(query, read_opts(socket)) do
      {:ok, variables} ->
        variables

      {:error, error} ->
        Logger.warning(
          "Failed to load global variables for tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp load_env_variables(socket, environment_id) do
    # Only select fields needed for display
    query =
      Variable
      |> Ash.Query.filter(environment_id == ^environment_id)
      |> Ash.Query.sort(key: :asc)
      |> Ash.Query.select(variable_fields(socket))

    case Ash.read(query, read_opts(socket)) do
      {:ok, variables} ->
        variables

      {:error, error} ->
        Logger.warning(
          "Failed to load env variables for env #{environment_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp paginate_global_variables(socket, page) do
    Pagination.assign_page(socket, :global_variables, socket.assigns.all_global_variables, page)
  end

  defp paginate_env_variables(socket, page) do
    Pagination.assign_page(socket, :env_variables, socket.assigns.all_env_variables, page)
  end

  defp format_ash_error(error) when is_binary(error), do: error
  defp format_ash_error(error), do: ErrorMessage.human(error)
end
