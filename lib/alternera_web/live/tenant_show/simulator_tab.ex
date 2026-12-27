defmodule AlterneraWeb.TenantShow.SimulatorTab do
  @moduledoc """
  The **Simulator** page of a tenant's settings: the real systems its
  simulations may call and how fast (`Alternera.Testing.SimulatorHost`).

  The parent shows the page to tenant admins, where the tenant has the
  Simulator on. Every write asks for the switch again, as either can change
  under an open page; the role is the resource's policy.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.TenantFeatures
  alias Alternera.Testing.SimulatorHost
  alias AlterneraWeb.Components.HostPatternField
  alias AlterneraWeb.Tests.SimulationParts

  @empty_form %{"host_pattern" => "", "max_per_second" => ""}
  @turned_off "The simulator is turned off for this tenant."
  @gone "That host is gone."
  # Not `HostPattern.match_host_message/2`: it offers any host and a Port
  # condition, and an allowed host has neither.
  @not_a_host "Write one host (api.example.com), or *.example.com for every host below " <>
                "example.com. A port, a regular expression and \"any host\" are not possible here."

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       hosts: [],
       list_error: nil,
       show_modal: false,
       editing: nil,
       form: @empty_form,
       form_error: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    before = socket.assigns[:tenant_id]

    socket =
      assign(socket,
        tenant_id: assigns.tenant.id,
        current_user: assigns.current_user,
        timezone: assigns.timezone
      )

    {:ok, if(before == socket.assigns.tenant_id, do: socket, else: load(socket))}
  end

  @impl true
  def handle_event("new_host", _params, socket),
    do: {:noreply, open_modal(socket, nil, @empty_form)}

  def handle_event("edit_host", %{"id" => id}, socket) do
    case fetch(socket, id) do
      {:ok, host} ->
        form = %{
          "host_pattern" => host.host_pattern,
          "max_per_second" => to_string(host.max_per_second)
        }

        {:noreply, open_modal(socket, host, form)}

      {:error, message} ->
        {:noreply, refuse(socket, message)}
    end
  end

  def handle_event("hide_host_modal", _params, socket),
    do: {:noreply, assign(socket, :show_modal, false)}

  def handle_event("update_host_form", %{"host" => params}, socket),
    do: {:noreply, assign(socket, form: typed_form(params), form_error: nil)}

  def handle_event("save_host", %{"host" => params}, socket) do
    form = typed_form(params)
    socket = assign(socket, form: form, form_error: nil)

    with :ok <- switched_on(socket, "save"),
         :ok <- check_pattern(form["host_pattern"]),
         {:ok, _host} <- save(socket, socket.assigns.editing, attrs(form)) do
      notify_parent({:success, "Host saved"})
      {:noreply, socket |> assign(:show_modal, false) |> load()}
    else
      {:error, message} -> {:noreply, assign(socket, :form_error, message)}
    end
  end

  def handle_event("delete_host", %{"id" => id}, socket) do
    with :ok <- switched_on(socket, "delete"),
         {:ok, host} <- fetch(socket, id),
         :ok <- destroy(socket, host) do
      notify_parent({:success, "Host deleted"})
      {:noreply, load(socket)}
    else
      {:error, message} -> {:noreply, refuse(socket, message)}
    end
  end

  defp open_modal(socket, host, form),
    do: assign(socket, show_modal: true, editing: host, form: form, form_error: nil)

  # The list is read again: what was refused may no longer be what it shows.
  defp refuse(socket, message) do
    notify_parent({:error, message})
    load(socket)
  end

  defp notify_parent(msg), do: send(self(), {:simulator_tab_notify, msg})

  defp switched_on(socket, what) do
    if TenantFeatures.on?(socket.assigns.tenant_id, :simulator) do
      :ok
    else
      Logger.warning(
        "Refused to #{what} an allowed host in tenant #{socket.assigns.tenant_id}: the simulator is off"
      )

      {:error, @turned_off}
    end
  end

  defp typed_form(params), do: Map.new(@empty_form, fn {key, _} -> {key, text(params[key])} end)

  defp text(value) when is_binary(value), do: value
  defp text(_other), do: ""

  # A host is the same in any case, and two rows for one would each have a rate.
  defp attrs(form) do
    %{
      host_pattern: form["host_pattern"] |> String.trim() |> String.downcase(),
      max_per_second:
        case String.trim(form["max_per_second"]) do
          "" -> nil
          rate -> rate
        end
    }
  end

  defp check_pattern(typed) do
    case kind(typed) do
      kind when kind in [:empty, :invalid] ->
        Logger.warning("Refused allowed host #{inspect(typed)}")
        {:error, if(kind == :empty, do: "Write a host.", else: @not_a_host)}

      _host ->
        :ok
    end
  end

  defp kind(typed) do
    if HostPatternField.any_host_pattern?(typed) do
      :invalid
    else
      case HostPatternField.kind(typed) do
        {:invalid, _message} -> :invalid
        kind -> kind
      end
    end
  end

  defp as_user(socket),
    do: [actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id]

  defp save(socket, nil, attrs) do
    attrs
    |> Map.put(:tenant_id, socket.assigns.tenant_id)
    |> SimulatorHost.create(as_user(socket))
    |> written("save")
  end

  # The host is read again before the update: Ash skips a write it thinks
  # changes nothing, judged against the struct it is given.
  defp save(socket, editing, attrs) do
    with {:ok, host} <- fetch(socket, editing.id) do
      host |> SimulatorHost.update(attrs, as_user(socket)) |> written("save")
    end
  end

  defp destroy(socket, host),
    do: host |> SimulatorHost.destroy(as_user(socket)) |> written("delete")

  defp written({:error, error}, what) do
    Logger.error("Failed to #{what} an allowed host: #{inspect(error)}")
    {:error, message(error, what)}
  end

  defp written(done, _what), do: done

  defp message(%Ash.Error.Forbidden{}, what),
    do: "You don't have permission to #{what} an allowed host."

  defp message(%Ash.Error.Invalid{errors: errors}, what) do
    fields = Enum.map(errors, &Map.get(&1, :field))

    cond do
      Enum.any?(errors, &taken?/1) -> "That host is already in the list."
      :max_per_second in fields -> "The highest rate must be a whole number from 1 to 100,000."
      :host_pattern in fields -> @not_a_host
      true -> message(nil, what)
    end
  end

  defp message(_error, what), do: "The host could not be #{what}d. The error log says why."

  defp taken?(%{private_vars: vars}) when is_list(vars), do: vars[:constraint_type] == :unique
  defp taken?(_error), do: false

  defp fetch(socket, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %SimulatorHost{} = host} <-
           Ash.get(SimulatorHost, id, [error?: false] ++ as_user(socket)) do
      {:ok, host}
    else
      {:error, error} ->
        Logger.error("Failed to read an allowed host: #{inspect(error)}")
        {:error, "The host could not be read."}

      _none ->
        Logger.warning("Allowed host #{inspect(id)} is not in tenant #{socket.assigns.tenant_id}")

        {:error, @gone}
    end
  end

  defp load(socket) do
    case SimulatorHost.list(as_user(socket)) do
      {:ok, hosts} ->
        assign(socket, hosts: hosts, list_error: nil)

      {:error, error} ->
        Logger.error(
          "Failed to list the allowed hosts of tenant #{socket.assigns.tenant_id}: #{inspect(error)}"
        )

        assign(socket, hosts: [], list_error: "The allowed hosts could not be read.")
    end
  end

  defp rate(nil), do: "None"
  defp rate(max_per_second), do: "#{SimulationParts.number(max_per_second)} a second"

  @impl true
  def render(assigns) do
    ~H"""
    <div id="simulator-hosts-tab">
      <.alternera_section
        title="Allowed hosts"
        description="The real systems a simulation may call. A host that is not listed is never called. When several cover a host, the narrowest decides. Only tenant admins see this page."
      >
        <:action>
          <.help_link topic={:simulator_hosts} />
          <.alternera_button
            id="new-simulator-host"
            variant="primary"
            phx-click="new_host"
            phx-target={@myself}
            data-palette-section="Actions"
            data-palette-action
          >
            <.icon name="hero-plus" class="w-4 h-4 mr-1" /> New host
          </.alternera_button>
        </:action>

        <.callout :if={@list_error} id="simulator-hosts-error" kind={:error} class="mb-4">
          {@list_error}
        </.callout>

        <.alternera_simple_table
          :if={!@list_error}
          id="simulator-hosts-list"
          min_width="min-w-[40rem]"
          rows={@hosts}
          empty_message="No allowed hosts. Simulations reach mocks only."
          timezone={@timezone}
          resizable={false}
        >
          <:col :let={host} label="Host" class="flex-1 min-w-0">
            <div
              id={"simulator-host-#{host.id}"}
              class="truncate font-mono font-medium"
              title={host.host_pattern}
            >
              {host.host_pattern}
            </div>
          </:col>
          <:col :let={host} label="Highest rate" class="w-44 flex-shrink-0">
            <span id={"simulator-host-rate-#{host.id}"}>{rate(host.max_per_second)}</span>
          </:col>
          <:col label="Added" class="w-60 flex-shrink-0" type="datetime" field={:inserted_at}></:col>
          <:col :let={host} label="Actions" class="w-24 flex-shrink-0">
            <div class="flex items-center space-x-2">
              <button
                type="button"
                id={"edit-simulator-host-#{host.id}"}
                phx-click="edit_host"
                phx-value-id={host.id}
                phx-target={@myself}
                class="text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
                title="Edit"
                aria-label={"Edit #{host.host_pattern}"}
              >
                <.icon name="hero-pencil-square" class="w-4 h-4" />
              </button>
              <button
                type="button"
                id={"delete-simulator-host-#{host.id}"}
                phx-click="delete_host"
                phx-value-id={host.id}
                phx-target={@myself}
                data-confirm={"Delete the allowed host #{host.host_pattern}? Simulations can no longer call it, unless another row covers it. That goes for a run that is going too."}
                class="text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-300"
                title="Delete"
                aria-label={"Delete #{host.host_pattern}"}
              >
                <.icon name="hero-trash" class="w-4 h-4" />
              </button>
            </div>
          </:col>
        </.alternera_simple_table>
      </.alternera_section>

      <.alternera_modal
        id="simulator-host-modal"
        show={@show_modal}
        title={if @editing, do: "Edit host", else: "New host"}
        on_cancel="hide_host_modal"
        on_cancel_target={@myself}
        size="lg"
      >
        <:body>
          <form
            id="simulator-host-form"
            phx-submit="save_host"
            phx-change="update_host_form"
            phx-target={@myself}
            class="space-y-4"
          >
            <.callout :if={@form_error} id="simulator-host-form-error" kind={:error}>
              {@form_error}
            </.callout>

            <div>
              <.alternera_input
                id="simulator-host-pattern"
                label="Host"
                name="host[host_pattern]"
                value={@form["host_pattern"]}
                placeholder="api.example.com or *.example.com"
                maxlength={500}
                class="font-mono"
                autocomplete="off"
                aria-describedby="simulator-host-hint"
                required
              />
              <.host_hint kind={kind(@form["host_pattern"])} />
            </div>

            <div>
              <label
                for="simulator-host-rate"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Highest rate (optional)
              </label>
              <div class="flex items-center gap-2">
                <input
                  type="number"
                  id="simulator-host-rate"
                  name="host[max_per_second]"
                  value={@form["max_per_second"]}
                  min="1"
                  max="100000"
                  step="1"
                  aria-describedby="simulator-host-rate-unit simulator-host-rate-help"
                  class="alternera-input w-32"
                />
                <span id="simulator-host-rate-unit" class="text-sm text-gray-700 dark:text-gray-300">
                  requests a second
                </span>
              </div>
              <p id="simulator-host-rate-help" class="mt-1 text-xs text-gray-500 dark:text-gray-300">
                Shared by every run. Calls over it are held back, and the run shows how long.
              </p>
            </div>
          </form>
        </:body>
        <:actions>
          <.alternera_button variant="secondary" phx-click="hide_host_modal" phx-target={@myself}>
            Cancel
          </.alternera_button>
          <.alternera_button
            type="submit"
            variant="primary"
            form="simulator-host-form"
            id="save-simulator-host"
          >
            Save
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end

  attr :kind, :any, required: true

  defp host_hint(assigns) do
    ~H"""
    <p
      id="simulator-host-hint"
      class={[
        "mt-1 text-xs",
        if(@kind == :invalid,
          do: "text-red-600 dark:text-red-400",
          else: "text-gray-500 dark:text-gray-300"
        )
      ]}
    >
      {hint(@kind)}
    </p>
    """
  end

  defp hint(:empty), do: "One host, or *. and a domain for every host below it."
  defp hint(:exact), do: "This host alone."
  defp hint({:suffix, suffix}), do: "Every host below #{suffix}, not #{suffix} itself."
  defp hint(:invalid), do: @not_a_host
end
