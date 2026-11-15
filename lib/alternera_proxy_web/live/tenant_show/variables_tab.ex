defmodule AlterneraProxyWeb.TenantShow.VariablesTab do
  @moduledoc """
  LiveComponent for managing environments and variables in tenant page.
  Handles environments, global variables, and environment-specific variables.

  License gating: while the `:variables` licensed feature is off the parent
  hides the tab, whatever rows the tenant still holds. Every write handler
  checks the gate itself as well, for a licence that lapses under an open
  page.

  A global variable something outside a step reads (a plugin host's entry,
  `Pipelines.VariableReaders`) carries a badge per reader; deleting it asks
  first, naming them, and saving it says they take the new value. A name
  a reader lists that the tenant does not define is shown above the table.
  """

  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.AlterneraEmptyState
  require Logger
  require Ash.Query

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Pipelines.Conventions
  alias AlterneraProxy.Pipelines.VariableReaders
  alias AlterneraProxy.Testing.{Environment, Variable}
  alias AlterneraProxyWeb.Live.Shared.Pagination

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:environments_empty?, true)
      |> assign(:environments_list, [])
      |> Pagination.assign_page(:environments, [], 1)
      |> assign(:all_global_variables, [])
      |> assign(:variable_readers, [])
      |> assign(:missing_variables, [])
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
      |> assign(:licensed, AlterneraProxy.Licensing.feature_enabled?(:variables))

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

  def handle_event("delete_environment", %{"id" => env_id}, socket) do
    guard_licensed(socket, fn -> delete_environment(env_id, socket) end)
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
    guard_licensed(socket, fn -> delete_variable(var_id, socket) end)
  end

  # Private helpers

  defp delete_environment(env_id, socket) do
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

  defp delete_variable(var_id, socket) do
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

  # A saved key that breaks one of the tenant's warning conventions
  # (`Pipelines.Conventions`; a refusing one refused the save) is saved,
  # and the notice says which rule.
  # What a save means to the readers of the tenant's global variables (a
  # plugin host): `{before, after, value_changed?}`, `before` nil for a new
  # variable. A reader of the name the variable had loses it when the key,
  # the kind or the scope changed, and stops until it is defined again; a
  # reader of the name it has now takes the new value, its members
  # restarting one at a time, when the name is new to it or the value
  # changed. A description alone changes nothing for them, and a reader
  # that still lacks another name it lists (`missing_variables`, read after
  # the save) waits for that one instead of restarting.
  defp saved_notice(done, {before, var, value_changed?}, assigns) do
    done =
      [done | reader_notes(reader_name(before), reader_name(var), value_changed?, assigns)]
      |> Enum.join(". ")

    case Conventions.check(:variable_key, var.key, var.tenant_id) do
      [] -> {:success, done}
      warnings -> {:warning, "#{done}. " <> Enum.map_join(warnings, " ", &elem(&1, 1))}
    end
  end

  defp reader_notes(old_name, new_name, value_changed?, %{
         variable_readers: readers,
         missing_variables: missing
       }) do
    lost = if old_name && old_name != new_name, do: readers_named(readers, old_name), else: []

    {waiting, taking} =
      if new_name && (old_name != new_name or value_changed?),
        do: readers |> readers_named(new_name) |> Enum.split_with(&still_missing(missing, &1)),
        else: {[], []}

    lost_note =
      lost != [] &&
        "#{Enum.join(lost, ", ")} no longer find#{plural_s(lost)} #{old_name} and " <>
          "stop#{plural_s(lost)} until it is defined again"

    taking_note =
      taking != [] &&
        "#{Enum.join(taking, ", ")} restart#{plural_s(taking)} with the new value, " <>
          "one member at a time"

    Enum.filter([lost_note, taking_note], & &1) ++
      Enum.map(waiting, &waiting_note(&1, still_missing(missing, &1)))
  end

  defp waiting_note(label, [_one] = names), do: waiting_note(label, names, "it is")
  defp waiting_note(label, names), do: waiting_note(label, names, "they are")

  defp waiting_note(label, names, verb),
    do: "#{label} still lacks #{Enum.join(names, ", ")} and starts once #{verb} defined"

  # The name a reader lists for a global variable (`secret.KEY` for a
  # secret); nil for none or a variable of an environment, which no reader
  # reads.
  defp reader_name(%{is_global: true, key: key, is_secret: true}), do: "secret." <> key
  defp reader_name(%{is_global: true, key: key}), do: key
  defp reader_name(_other), do: nil

  defp readers_named(readers, name),
    do: for(%{label: label, variables: names} <- readers, name in names, do: label)

  # The names `label` lists that the tenant does not define; nil for none.
  defp still_missing(missing, label) do
    case for {name, labels} <- missing, label in labels, do: name do
      [] -> nil
      names -> names
    end
  end

  defp plural_s([_one]), do: "s"
  defp plural_s(_many), do: ""

  # A secret's field is blank unless a new value was typed; a plain one
  # always holds the value.
  defp value_changed?(%{is_secret: true}, %{"value" => ""}), do: false
  defp value_changed?(%{is_secret: true}, _params), do: true
  defp value_changed?(var, params), do: Map.get(params, "value") != var.value

  # What reads the tenant's global variables outside a step, and the names
  # they list that the tenant does not define.
  defp assign_readers(socket) do
    readers = VariableReaders.for_tenant(socket.assigns.tenant.id)

    defined =
      MapSet.new(socket.assigns.all_global_variables, fn var ->
        if var.is_secret, do: "secret." <> var.key, else: var.key
      end)

    socket
    |> assign(:variable_readers, readers)
    |> assign(:missing_variables, VariableReaders.missing(readers, defined))
  end

  @doc false
  def readers_of(readers, var), do: VariableReaders.of(readers, var.key, var.is_secret)

  @doc false
  def delete_confirmation(readers, var) do
    case readers_of(readers, var) do
      [] ->
        "Are you sure you want to delete this variable?"

      labels ->
        "#{Enum.join(labels, ", ")} read#{if length(labels) == 1, do: "s"} this variable, " <>
          "and stop#{if length(labels) == 1, do: "s"} until it is defined again. Delete it?"
    end
  end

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

  defp read_opts(socket),
    do: [tenant: socket.assigns.tenant.id, actor: socket.assigns.current_user]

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
      {:ok, var} ->
        socket =
          socket
          |> assign(:show_variable_modal, false)
          |> reload_variables()

        notify_parent(saved_notice("Variable created", {nil, var, true}, socket.assigns))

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
      {:ok, updated_var} ->
        socket =
          socket
          |> assign(:show_variable_modal, false)
          |> reload_variables()

        notify_parent(
          saved_notice(
            "Variable updated",
            {var, updated_var, value_changed?(var, params)},
            socket.assigns
          )
        )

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
    |> assign_readers()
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
    |> assign_readers()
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
      |> Ash.Query.select([:id, :key, :value, :description, :is_secret])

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
      |> Ash.Query.select([:id, :key, :value, :description, :is_secret])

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
