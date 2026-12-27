defmodule AlterneraWeb.TenantShow.EnvironmentsTab do
  @moduledoc """
  LiveComponent for the tenant's environments (Development, Staging, …):
  the list in the tenant's order, New environment, Edit, Delete, and Move
  up / Move down, which set the order through `Environment.reorder/2`.

  The form also places the environment on git: its branch, where it runs
  and whether a release arriving on the branch is made live at once. The
  tenant's repository itself is `TenantShow.GitConnectionSection`, the
  Git repository page beside this one in the Releases group.

  The form holds the environment's settings too: the Configuration step's
  fields (`Components.SettingOverridesFields`), each leaving the tenant's
  setting when empty. The environment's write reads them
  (`Testing.Changes.NormalizeEnvironmentSettings`) and refuses a value it
  cannot read, which the form shows as its error.

  The list is not paginated: an order split across pages reads wrong, and a
  tenant keeps few environments.

  License gating: while the `:environments` licensed feature is off the
  parent hides the page. Creating, changing and reordering check the gate
  here as well, for a licence that lapses under an open page; deleting does
  not, as `Environment`'s policies let it through so a lapsed tenant can
  always remove one. Who may write is the resource's policies' call
  (tenant_admin); a refusal shows as an error.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.AlterneraEmptyState
  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Testing.Environment
  alias AlterneraWeb.Components.SettingOverridesFields

  @default_color "#6B7280"

  # Starts the id and name of every settings field of the form.
  @settings_prefix "environment-settings"
  @source_options [{"Releases made live in it", "releases"}, {"What is saved", "saves"}]
  @location_options [{"On this installation", "local"}, {"On another installation", "remote"}]

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:environments, [])
      |> assign(:show_environment_modal, false)
      |> assign(:editing_environment, nil)
      |> assign(:environment_form, blank_form())
      |> assign(:environment_settings, %{})
      |> assign(:environment_form_error, nil)
      |> assign(:settings_prefix, @settings_prefix)
      |> assign(:source_options, @source_options)
      |> assign(:location_options, @location_options)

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
      |> assign(:releases?, not Alternera.TenantFeatures.off?(tenant.id, :releases))
      |> assign(
        :compile_licensed,
        Alternera.Licensing.feature_enabled?(:compiled_pipelines)
      )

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
        |> assign(:environment_settings, %{})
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
              "color" => env.color || @default_color,
              "source" => to_string(env.source || :releases),
              "git_branch" => env.git_branch || "",
              "location" => to_string(env.location || :local),
              "activate_on_arrival" => to_string(env.activate_on_arrival == true),
              "compile_releases" => to_string(env.compile_releases == true)
            })
            |> assign(:environment_settings, env.settings || %{})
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

  # The form's change: its fields carry no change event of their own, so
  # every change sends the whole form.
  def handle_event("update_environment_form", params, socket) do
    {:noreply,
     socket
     |> assign(
       :environment_form,
       Map.get(params, "environment_form", socket.assigns.environment_form)
     )
     |> assign(:environment_settings, settings_of(params, socket))}
  end

  def handle_event("save_environment", %{"environment_form" => form} = params, socket) do
    guard_licensed(socket, fn ->
      socket = assign(socket, :environment_settings, settings_of(params, socket))

      case socket.assigns.editing_environment do
        nil -> create_environment(form, socket)
        env -> update_environment(env, form, socket)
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

    attrs =
      params
      |> form_attrs(socket)
      |> Map.put(:tenant_id, tenant_id)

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
    attrs = form_attrs(params, socket)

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

  # The settings as the form's fields left them.
  defp settings_of(params, socket),
    do:
      SettingOverridesFields.settings_from_params(
        socket.assigns.environment_settings,
        params,
        @settings_prefix
      )

  @doc "How many settings an environment overrides, as its row says it."
  @spec settings_summary(map() | nil) :: String.t()
  def settings_summary(settings) when map_size(settings) > 0 do
    case map_size(settings) do
      1 -> "1 setting"
      n -> "#{n} settings"
    end
  end

  def settings_summary(_settings), do: "Tenant's"

  defp form_attrs(params, socket) do
    %{
      name: params["name"],
      description: params["description"],
      color: params["color"],
      source: params["source"] || "releases",
      settings: socket.assigns.environment_settings,
      git_branch: params["git_branch"],
      location: params["location"] || "local",
      # The boxes are shown only where they apply; hidden, they are off.
      activate_on_arrival:
        params["activate_on_arrival"] == "true" and params["source"] != "saves",
      compile_releases:
        params["compile_releases"] == "true" and params["location"] != "remote" and
          params["source"] != "saves"
    }
  end

  defp blank_form,
    do: %{
      "name" => "",
      "description" => "",
      "color" => @default_color,
      "source" => "releases",
      "git_branch" => "",
      "location" => "local",
      "activate_on_arrival" => "false",
      "compile_releases" => "false"
    }

  # The order buttons of row `index`: the built-in Saved environment stays
  # first, so it has none and nothing moves above it.
  defp move_buttons(environments, env, index) do
    floor = if match?([%{builtin: true} | _], environments), do: 1, else: 0

    [
      {"up", "hero-chevron-up", not env.builtin and index > floor},
      {"down", "hero-chevron-down", not env.builtin and index < length(environments) - 1}
    ]
  end

  # What a form without the release fields sends back as it is stored.
  defp kept_fields(%{builtin: true}), do: ~w(git_branch)

  defp kept_fields(_environment),
    do: ~w(source git_branch location activate_on_arrival compile_releases)

  defp builtin?(%{builtin: true}), do: true
  defp builtin?(_environment), do: false

  # Releases, or false with the feature off: Live then runs what is saved.
  defp source_label(saves) when saves in [:saves, false], do: "What is saved"
  defp source_label(_releases), do: "Releases"

  defp read_opts(socket),
    do: [tenant: socket.assigns.tenant.id, actor: socket.assigns.current_user]

  defp notify_parent(msg), do: send(self(), {:environments_tab_notify, msg})
end
