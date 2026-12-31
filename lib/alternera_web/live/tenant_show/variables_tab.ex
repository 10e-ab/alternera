defmodule AlterneraWeb.TenantShow.VariablesTab do
  @moduledoc """
  LiveComponent for the tenant's variables, as one table: a row per key, a
  Global column, then a column per environment in the tenant's order
  (`EnvironmentTag.load/2`). A request in an environment takes that
  environment's value of a key; a key the environment does not set falls
  through to Global, which the cell says ("uses Global"). The environments
  themselves are managed on their own page
  (`AlterneraWeb.TenantShow.EnvironmentsTab`).

  A cell opens the variable dialog for its key and column: editing the
  variable the cell holds, or creating one for that key there, prefilled
  with the global's secret flag. The tab reads all of the tenant's
  variables in one query and its environments in another, and pages by
  key.

  The environment columns show only while `:environments` is licensed;
  `Variable` refuses a non-global write without it.

  A global variable something outside a step reads (a plugin host's entry,
  `Pipelines.VariableReaders`) carries a badge per reader; deleting it asks
  first, naming them, and saving it says they take the new value. A name
  a reader lists that the tenant does not define is shown above the table.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.EnvironmentTag, only: [environment_tag: 1]

  require Logger
  require Ash.Query

  alias Alternera.ErrorMessage
  alias Alternera.Pipelines.Conventions
  alias Alternera.Pipelines.VariableReaders
  alias Alternera.Testing.Variable
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Live.Shared.Pagination

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:loaded?, false)
      |> assign(:environments_list, [])
      |> assign(:all_global_variables, [])
      |> assign(:variable_readers, [])
      |> assign(:missing_variables, [])
      |> assign(:all_variable_rows, [])
      |> assign(:variable_rows, [])
      |> assign(:variable_rows_page, 1)
      |> assign(:variable_rows_total_pages, 1)
      |> assign(:variable_rows_total_count, 0)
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
  # An environment was added, renamed or deleted beside this section.
  def update(%{reload_environments: true}, socket),
    do: {:ok, load_environments_and_variables(socket)}

  def update(%{tenant: tenant, current_user: current_user} = _assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(
        :environments_licensed,
        Alternera.Licensing.feature_enabled?(:environments)
      )

    # Load environments and variables if not already loaded or if tenant changed
    socket =
      if not socket.assigns.loaded? or Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> assign(:loaded?, true)
        |> load_environments_and_variables()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("variables_page", %{"page" => page}, socket) do
    {:noreply, paginate_rows(socket, Pagination.parse_page(page))}
  end

  # Variable modal handlers. With no params it is a new global variable;
  # a cell passes its key and column (`environment-id`, or `is-global`),
  # and a new variable of an environment starts with the global's secret
  # flag.
  def handle_event("show_create_variable_modal", params, socket) do
    environment_id = blank_to_nil(params["environment-id"])
    key = params["key"] || ""

    socket =
      socket
      |> assign(:show_variable_modal, true)
      |> assign(:editing_variable, nil)
      |> assign(:variable_form, %{
        "key" => key,
        "value" => "",
        "description" => "",
        "is_secret" => to_string(global_secret?(socket, key)),
        "is_global" => to_string(is_nil(environment_id)),
        "environment_id" => environment_id
      })
      |> assign(:variable_form_error, nil)

    {:noreply, socket}
  end

  def handle_event("edit_variable", %{"id" => var_id}, socket) do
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
  end

  def handle_event("hide_variable_modal", _params, socket) do
    {:noreply, assign(socket, :show_variable_modal, false)}
  end

  def handle_event("update_variable_form", %{"variable_form" => params}, socket) do
    {:noreply, assign(socket, :variable_form, params)}
  end

  def handle_event("save_variable", %{"variable_form" => params}, socket) do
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
  end

  def handle_event("delete_variable", %{"id" => var_id}, socket) do
    delete_variable(var_id, socket)
  end

  # Private helpers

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
  def delete_confirmation(_readers, %{is_global: false}),
    do: "Are you sure you want to delete this variable?"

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

  defp read_opts(socket),
    do: [tenant: socket.assigns.tenant.id, actor: socket.assigns.current_user]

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
    socket
    |> assign_variables(load_variables(socket))
    |> paginate_rows(socket.assigns.variable_rows_page)
  end

  defp load_environments_and_variables(socket) do
    socket
    |> assign(:environments_list, load_environments(socket))
    |> assign_variables(load_variables(socket))
    |> paginate_rows(1)
  end

  # The globals (for the readers) and the table's rows: one per key, by
  # key, of the globals and the variables of the environments shown. A
  # variable of an environment not shown (none while `:environments` is
  # unlicensed) adds no row.
  defp assign_variables(socket, variables) do
    shown = MapSet.new(socket.assigns.environments_list, & &1.id)
    globals = Enum.filter(variables, & &1.is_global)

    rows =
      variables
      |> Enum.filter(&(&1.is_global or MapSet.member?(shown, &1.environment_id)))
      |> Enum.group_by(& &1.key)
      |> Enum.sort_by(fn {key, _vars} -> key end)
      |> Enum.map(fn {key, vars} -> variable_row(key, vars) end)

    socket
    |> assign(:all_global_variables, globals)
    |> assign(:all_variable_rows, rows)
    |> assign_readers()
  end

  defp variable_row(key, vars) do
    {globals, own} = Enum.split_with(vars, & &1.is_global)
    %{key: key, global: List.first(globals), by_env: Map.new(own, &{&1.environment_id, &1})}
  end

  # The tenant's environments in their order, a column each; none while
  # `:environments` is unlicensed, as the columns are hidden then.
  defp load_environments(%{assigns: %{environments_licensed: false}}), do: []

  defp load_environments(socket),
    do: EnvironmentTag.load(socket.assigns.tenant.id, socket.assigns.current_user)

  # Every variable of the tenant, global and of each environment, in one
  # read.
  defp load_variables(socket) do
    tenant_id = socket.assigns.tenant.id

    query =
      Variable
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.Query.sort(key: :asc)
      |> Ash.Query.select([
        :id,
        :key,
        :value,
        :description,
        :is_secret,
        :is_global,
        :environment_id
      ])

    case Ash.read(query, read_opts(socket)) do
      {:ok, variables} ->
        variables

      {:error, error} ->
        Logger.warning("Failed to load variables for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  defp paginate_rows(socket, page) do
    Pagination.assign_page(socket, :variable_rows, socket.assigns.all_variable_rows, page)
  end

  defp global_secret?(socket, key) do
    Enum.any?(socket.assigns.all_global_variables, &(&1.key == key and &1.is_secret))
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  @doc false
  # What a cell of `row` in `column` (nil for Global, else an environment)
  # holds: `{:own, var}`, `:uses_global` for an environment that does not
  # set a key Global does, `:unset` otherwise.
  def cell_state(%{global: global}, nil), do: if(global, do: {:own, global}, else: :unset)

  def cell_state(%{global: global, by_env: by_env}, %{id: env_id}) do
    case Map.fetch(by_env, env_id) do
      {:ok, var} -> {:own, var}
      :error when not is_nil(global) -> :uses_global
      :error -> :unset
    end
  end

  @doc false
  def column_id(nil), do: "global"
  def column_id(%{id: id}), do: id

  attr :row, :map, required: true
  attr :column, :map, default: nil, doc: "nil for Global, else an environment"
  attr :readers, :list, required: true
  attr :myself, :any, required: true

  # One cell of the table. A held value is a button that edits it, with a
  # delete beside it; an empty cell is a button that creates one for the
  # key in this column. "uses Global" and "—" (not set) differ in words,
  # not only in shade.
  defp variable_cell(assigns) do
    assigns =
      assigns
      |> assign(:state, cell_state(assigns.row, assigns.column))
      |> assign(:col_id, column_id(assigns.column))

    ~H"""
    <td id={"variable-cell-#{@row.key}-#{@col_id}"} class="align-top">
      <%= case @state do %>
        <% {:own, var} -> %>
          <div class="flex items-center gap-1 min-w-0">
            <button
              id={"edit-variable-#{var.id}"}
              type="button"
              phx-click="edit_variable"
              phx-value-id={var.id}
              phx-target={@myself}
              title={var.description || "Edit"}
              aria-label={"Edit #{@row.key}"}
              class="group flex items-center gap-1 min-w-0 max-w-[16rem] rounded px-1 -mx-1 text-left hover:bg-gray-100 dark:hover:bg-gray-700"
            >
              <%= if var.is_secret do %>
                <span class="inline-flex items-center gap-1 font-mono text-gray-500 dark:text-gray-300">
                  <.icon name="hero-key" class="w-4 h-4 shrink-0" />
                  <span class="sr-only">Secret</span> ••••••••
                </span>
              <% else %>
                <span class="font-mono truncate text-gray-900 dark:text-white">{var.value}</span>
              <% end %>
              <.icon
                name="hero-pencil-square"
                class="w-3.5 h-3.5 shrink-0 text-gray-400 opacity-0 group-hover:opacity-100 group-focus-visible:opacity-100"
              />
            </button>
            <button
              id={"delete-variable-#{var.id}"}
              type="button"
              phx-click="delete_variable"
              phx-value-id={var.id}
              phx-target={@myself}
              data-confirm={delete_confirmation(@readers, var)}
              class="alternera-icon-btn text-red-600 dark:text-red-400 shrink-0"
              title="Delete"
              aria-label={"Delete #{@row.key}"}
            >
              <.icon name="hero-trash" class="w-4 h-4" />
            </button>
          </div>
        <% state -> %>
          <button
            id={"new-variable-#{@row.key}-#{@col_id}"}
            type="button"
            phx-click="show_create_variable_modal"
            phx-value-key={@row.key}
            phx-value-is-global={to_string(is_nil(@column))}
            phx-value-environment-id={@column && @column.id}
            phx-target={@myself}
            title={"Set #{@row.key} here"}
            class="rounded px-1 -mx-1 text-left text-gray-400 dark:text-gray-500 hover:bg-gray-100 dark:hover:bg-gray-700"
          >
            <%= if state == :uses_global do %>
              <span class="italic">uses Global</span>
            <% else %>
              <span aria-hidden="true">—</span><span class="sr-only">Not set</span>
            <% end %>
          </button>
      <% end %>
    </td>
    """
  end

  defp format_ash_error(error) when is_binary(error), do: error
  defp format_ash_error(error), do: ErrorMessage.human(error)
end
