defmodule AlterneraWeb.SystemsLive.Show do
  @moduledoc """
  A system's page (spec 070), `/systems/:id`, where `:id` is the system's
  id or key: what it is, its endpoints, the configuration that belongs to
  it and its traffic.

    * **Endpoints**: each host pattern and the environment it applies to
      (every environment when none). A tenant admin adds, edits and removes
      them; a refusal (a tie with another system's endpoint, a pattern the
      registry does not take) shows in the form.
    * **Configuration**: `Landscape.Links.for_system/3` over the tenant's
      objects, per kind, each a full or a partial match. A kind whose read
      failed says so rather than showing none. The objects are read
      (`Links.read_objects/1`, as the system) only after this user's read of
      the system itself succeeded, as `Links` asks.
    * **Traffic**: `Landscape.Traffic.for_system/3` over the window
      (`?days=`), read with `start_async/3`; a failed read shows no figures.

  The matcher is the tenant's (`Systems.matcher/2`), not the system's
  alone: whether a host is this system's depends on the other systems'
  endpoints too. A write rereads the system and the matcher and re-derives
  the configuration and the traffic's hosts.

  Edit and Delete are in the heading's actions menu, for a tenant admin or
  super admin only (`SystemsLive.Components.can_admin?/3`), and each write
  event checks that again. A system that is not there (or not readable)
  sends the user back to `/systems` with a flash.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.SystemsLive.Components

  alias Alternera.ErrorMessage
  alias Alternera.Landscape.Links
  alias Alternera.Landscape.Systems
  alias Alternera.Landscape.Traffic
  alias Alternera.Testing.Environment

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @write_events ~w(edit_system save_system delete_system add_endpoint edit_endpoint
                   save_endpoint delete_endpoint)

  @kind_titles %{
    reverse_sites: "Sites",
    pipelines: "Pipelines",
    api_definitions: "API definitions",
    auth_profiles: "Auth profiles",
    client_certificates: "Upstream client certificates",
    ca_certificates: "CA certificates"
  }

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "System")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:can_admin, can_admin?(user, tenant_id, socket.assigns[:mount_memberships]))
     |> assign(:system, nil)
     |> assign(:matcher, nil)
     |> assign(:links, nil)
     |> assign(:links_error, nil)
     |> assign(:environments, [])
     |> assign(:days, nil)
     |> assign(:traffic, :loading)
     |> assign(:hosts, [])
     |> assign(:totals, nil)
     |> assign(:modal, nil)
     |> assign(:system_form, nil)
     |> assign(:form_error, nil)
     |> assign(:endpoint_form, endpoint_form())
     |> assign(:endpoint_error, nil)
     |> assign(:edit_endpoint_form, endpoint_form())
     |> assign(:edit_endpoint_error, nil)}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    socket =
      if socket.assigns.system && id in [socket.assigns.system.id, socket.assigns.system.key],
        do: socket,
        else: load_system(socket, id)

    case socket.assigns.system do
      nil ->
        {:noreply, socket}

      _system ->
        days = parse_days(params)

        if days == socket.assigns.days,
          do: {:noreply, socket},
          else: {:noreply, socket |> assign(:days, days) |> read_traffic()}
    end
  end

  defp read_traffic(socket) do
    tenant_id = socket.assigns.tenant_id
    {from, to} = window(socket.assigns.days)

    socket
    |> assign(:traffic, :loading)
    |> derive()
    |> start_async(:traffic, fn -> Traffic.read(tenant_id, from, to) end)
  end

  @impl true
  def handle_async(:traffic, {:ok, {:ok, rows}}, socket),
    do: {:noreply, socket |> assign(:traffic, {:ok, rows}) |> derive()}

  def handle_async(:traffic, {:ok, {:error, error}}, socket) do
    Logger.error(
      "Systems: failed to read the traffic of system #{socket.assigns.system.id}: " <>
        inspect(error)
    )

    {:noreply, socket |> assign(:traffic, :failed) |> derive()}
  end

  def handle_async(:traffic, {:exit, reason}, socket) do
    Logger.error(
      "Systems: the traffic read of system #{socket.assigns.system.id} exited: " <>
        inspect(reason)
    )

    {:noreply, socket |> assign(:traffic, :failed) |> derive()}
  end

  # ── events ──────────────────────────────────────────────────────────

  @impl true
  def handle_event("window", %{"days" => days}, socket) do
    query = Map.put(socket.assigns.tenant_query, "days", days)
    {:noreply, push_patch(socket, to: href(query, "/systems/#{socket.assigns.system.id}"))}
  end

  def handle_event("close_modal", _params, socket),
    do: {:noreply, assign(socket, modal: nil, form_error: nil, edit_endpoint_error: nil)}

  def handle_event("change_system", %{"system" => params}, socket),
    do: {:noreply, assign(socket, :system_form, to_form(params, as: :system))}

  def handle_event("change_endpoint", %{"endpoint" => params}, socket),
    do: {:noreply, assign(socket, :endpoint_form, to_form(params, as: :endpoint))}

  def handle_event("change_edit_endpoint", %{"endpoint" => params}, socket),
    do: {:noreply, assign(socket, :edit_endpoint_form, to_form(params, as: :endpoint))}

  def handle_event(event, params, socket) when event in @write_events do
    if socket.assigns.can_admin do
      write_event(event, params, socket)
    else
      Logger.error(
        "Systems: #{event} refused for user #{socket.assigns.current_user.id}: not a tenant admin"
      )

      {:noreply, put_flash(socket, :error, "Only a tenant admin can change systems.")}
    end
  end

  defp write_event("edit_system", _params, socket) do
    {:noreply,
     assign(socket,
       modal: :edit_system,
       system_form: edit_system_form(socket.assigns.system),
       form_error: nil
     )}
  end

  defp write_event("save_system", %{"system" => params}, socket) do
    system = socket.assigns.system

    case Systems.update(system, socket.assigns.current_user, system_attrs(params)) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(modal: nil, form_error: nil)
         |> put_flash(:info, "System #{updated.name} saved.")
         |> reload()}

      {:error, error} ->
        Logger.error("Systems: failed to update system #{system.id}: #{inspect(error)}")

        {:noreply,
         assign(socket,
           form_error: ErrorMessage.human(error),
           system_form: to_form(params, as: :system)
         )}
    end
  end

  defp write_event("delete_system", _params, socket) do
    system = socket.assigns.system

    case Systems.delete(system, socket.assigns.current_user) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "System #{system.name} deleted.")
         |> push_navigate(to: href(socket.assigns.tenant_query, "/systems"))}

      {:error, error} ->
        Logger.error("Systems: failed to delete system #{system.id}: #{inspect(error)}")

        {:noreply,
         put_flash(socket, :error, "Could not delete the system: " <> ErrorMessage.human(error))}
    end
  end

  defp write_event("add_endpoint", %{"endpoint" => params}, socket) do
    system = socket.assigns.system

    case Systems.add_endpoint(system, socket.assigns.current_user, endpoint_attrs(params)) do
      {:ok, endpoint} ->
        {:noreply,
         socket
         |> assign(endpoint_form: endpoint_form(), endpoint_error: nil)
         |> put_flash(:info, "Endpoint #{endpoint.host_pattern} added.")
         |> reload()}

      {:error, error} ->
        Logger.error(
          "Systems: failed to add endpoint #{inspect(params["host_pattern"])} to system " <>
            "#{system.id}: #{inspect(error)}"
        )

        {:noreply,
         assign(socket,
           endpoint_error: ErrorMessage.human(error),
           endpoint_form: to_form(params, as: :endpoint)
         )}
    end
  end

  defp write_event("edit_endpoint", %{"id" => id}, socket) do
    case find_endpoint(socket, id) do
      nil ->
        Logger.error("Systems: edit_endpoint named no endpoint of the system: #{inspect(id)}")
        {:noreply, put_flash(socket, :error, "That endpoint is no longer there.")}

      endpoint ->
        {:noreply,
         assign(socket,
           modal: {:edit_endpoint, endpoint.id},
           edit_endpoint_form: endpoint_form(endpoint),
           edit_endpoint_error: nil
         )}
    end
  end

  defp write_event("save_endpoint", %{"endpoint" => params}, socket) do
    with {:edit_endpoint, id} <- socket.assigns.modal,
         endpoint when not is_nil(endpoint) <- find_endpoint(socket, id) do
      case Systems.update_endpoint(endpoint, socket.assigns.current_user, endpoint_attrs(params)) do
        {:ok, updated} ->
          {:noreply,
           socket
           |> assign(modal: nil, edit_endpoint_error: nil)
           |> put_flash(:info, "Endpoint #{updated.host_pattern} saved.")
           |> reload()}

        {:error, error} ->
          Logger.error("Systems: failed to update endpoint #{endpoint.id}: #{inspect(error)}")

          {:noreply,
           assign(socket,
             edit_endpoint_error: ErrorMessage.human(error),
             edit_endpoint_form: to_form(params, as: :endpoint)
           )}
      end
    else
      _none ->
        Logger.error(
          "Systems: save_endpoint with no endpoint open: #{inspect(socket.assigns.modal)}"
        )

        {:noreply, assign(socket, modal: nil)}
    end
  end

  defp write_event("delete_endpoint", %{"id" => id}, socket) do
    case find_endpoint(socket, id) do
      nil ->
        Logger.error("Systems: delete_endpoint named no endpoint of the system: #{inspect(id)}")
        {:noreply, put_flash(socket, :error, "That endpoint is no longer there.")}

      endpoint ->
        case Systems.delete_endpoint(endpoint, socket.assigns.current_user) do
          :ok ->
            {:noreply,
             socket
             |> put_flash(:info, "Endpoint #{endpoint.host_pattern} removed.")
             |> reload()}

          {:error, error} ->
            Logger.error("Systems: failed to delete endpoint #{endpoint.id}: #{inspect(error)}")

            {:noreply,
             put_flash(
               socket,
               :error,
               "Could not remove the endpoint: " <> ErrorMessage.human(error)
             )}
        end
    end
  end

  # ── data ────────────────────────────────────────────────────────────

  defp reload(socket), do: socket |> load_system(socket.assigns.system.id) |> derive()

  defp load_system(%{assigns: %{tenant_id: nil}} = socket, _id) do
    socket
    |> put_flash(:error, "Choose a tenant to see its systems.")
    |> push_navigate(to: "/systems")
  end

  defp load_system(socket, id) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case Systems.get(tenant_id, actor, id) do
      {:ok, nil} ->
        Logger.warning("Systems: no system #{inspect(id)} in tenant #{tenant_id}")
        not_found(socket, "No system #{id} in this tenant.")

      {:ok, system} ->
        socket
        |> assign(:system, system)
        |> assign(:page_title, "System: #{system.name}")
        |> load_links(system)
        |> load_environments()

      {:error, error} ->
        Logger.error(
          "Systems: failed to read system #{inspect(id)} in #{tenant_id}: #{inspect(error)}"
        )

        not_found(socket, "The system could not be read: " <> ErrorMessage.human(error))
    end
  end

  defp not_found(socket, message) do
    socket
    |> assign(:system, nil)
    |> put_flash(:error, message)
    |> push_navigate(to: href(socket.assigns.tenant_query, "/systems"))
  end

  # The tenant's matcher, and the configuration of the system by it. Only
  # called once the user's own read of the system succeeded (`Links`).
  defp load_links(socket, system) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case Systems.matcher(tenant_id, actor) do
      {:ok, matcher} ->
        links = tenant_id |> Links.read_objects() |> Links.for_system(matcher, system.id)
        assign(socket, matcher: matcher, links: links, links_error: nil)

      {:error, error} ->
        Logger.error("Systems: failed to read the endpoints of #{tenant_id}: #{inspect(error)}")

        assign(socket,
          matcher: nil,
          links: nil,
          links_error: "The endpoints could not be read: " <> ErrorMessage.human(error)
        )
    end
  end

  defp load_environments(socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case Environment.by_tenant(tenant_id, actor: actor, tenant: tenant_id) do
      {:ok, environments} ->
        assign(socket, :environments, Enum.sort_by(environments, &String.downcase(&1.name)))

      {:error, error} ->
        Logger.error(
          "Systems: failed to read the environments of #{tenant_id}: #{inspect(error)}"
        )

        assign(socket, :environments, [])
    end
  end

  # The system's hosts of the traffic read, by the tenant's matcher. With
  # no matcher (its read failed) the traffic cannot be attributed: failed.
  defp derive(socket) do
    case {socket.assigns.traffic, socket.assigns.matcher} do
      {{:ok, rows}, matcher} when not is_nil(matcher) ->
        hosts = Traffic.for_system(rows, matcher, socket.assigns.system.id)
        assign(socket, hosts: hosts, totals: Traffic.totals(hosts))

      _other ->
        assign(socket, hosts: [], totals: nil)
    end
  end

  defp find_endpoint(socket, id),
    do: Enum.find(socket.assigns.system.endpoints, &(&1.id == id))

  defp endpoint_form(endpoint \\ nil) do
    to_form(
      %{
        "host_pattern" => (endpoint && endpoint.host_pattern) || "",
        "environment_id" => (endpoint && endpoint.environment_id) || ""
      },
      as: :endpoint
    )
  end

  defp endpoint_attrs(params) do
    %{
      host_pattern: String.trim(params["host_pattern"] || ""),
      environment_id: params["environment_id"] || ""
    }
  end

  @doc false
  def kind_title(kind), do: Map.fetch!(@kind_titles, kind)

  @doc false
  # Where an object of `kind` is configured.
  def object_href(:reverse_sites, _id, tenant_id),
    do: "/tenants/#{tenant_id}?tenants_tab=reverse_sites"

  def object_href(:pipelines, id, _tenant_id), do: "/pipelines/#{id}/flow"

  def object_href(:api_definitions, id, _tenant_id),
    do: "/pipelines?" <> URI.encode_query(%{"pipelines_tab" => "apis", "api_definition" => id})

  def object_href(:auth_profiles, _id, tenant_id),
    do: "/tenants/#{tenant_id}?tenants_tab=authorization"

  def object_href(:client_certificates, _id, tenant_id),
    do: "/tenants/#{tenant_id}?tenants_tab=client_certificates"

  def object_href(:ca_certificates, _id, tenant_id),
    do: "/tenants/#{tenant_id}?tenants_tab=ssl_verification"

  @doc false
  def environment_options(environments),
    do: [{"Every environment", ""} | Enum.map(environments, &{&1.name, &1.id})]

  @doc false
  def environment_name(%{environment_id: nil}), do: "Every environment"
  def environment_name(%{environment: %{name: name}}), do: name
  def environment_name(%{environment_id: id}), do: id
end
