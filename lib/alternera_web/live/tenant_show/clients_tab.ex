defmodule AlterneraWeb.TenantShow.ClientsTab do
  @moduledoc """
  LiveComponent for managing clients in tenant settings.
  Loads data asynchronously to avoid blocking the UI.
  """

  use AlterneraWeb, :live_component

  require Logger
  require Ash.Query

  alias Alternera.Accounts.{
    Client,
    ClientApiKey,
    ClientJwtSubject,
    ProxyIpAddress
  }

  alias Alternera.Partition.UUIDv7
  alias Alternera.SSL.ProxyClientCertificate
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Live.Shared.Pagination
  alias AlterneraWeb.OfflineGuard
  alias AlterneraWeb.TenantShow.{ClientAccess, ClientForm, ClientUsage}
  alias AlterneraWeb.Workbench.ClientItem

  import EnvironmentTag, only: [environment_tag: 1]

  import ClientForm,
    only: [
      format_auth_method: 1,
      get_client: 3,
      lapsed_version_pins: 2
    ]

  @read_again_ms 5_000

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_clients, [])
      |> Pagination.assign_page(:clients, [], 1)
      |> assign(:loading, true)
      |> assign(:usage_user, nil)
      |> assign(:access_user, nil)
      |> assign(:client_access, nil)
      |> assign(:usage_plan, nil)
      |> assign(:usage, nil)
      |> assign(:usage_site_names, %{})
      |> assign(:can_reset_usage, false)
      |> assign_compiled_versions_licensed()

    {:ok, socket}
  end

  @impl true
  # Access certificates are managed in a sibling section of this same tab, so
  # the per-row cert-count indicator and no-cert warnings have to be refreshed
  # when a registration is created, generated, deleted or (de)activated (the
  # tenant-scoped clause below only reloads on a tenant change). Reuses the
  # async Task loader, so the rows arrive via the __async_clients__ clause.
  def update(%{reload_clients: true}, socket) do
    {:ok, socket |> assign_compiled_versions_licensed() |> load_clients_async()}
  end

  # Handle async data arriving from Task. The rows are held whole and sliced in
  # memory: a tenant has tens of clients, and every reload (create, delete,
  # version change) re-reads the list anyway. Staying on the current page keeps
  # an edit from throwing the operator back to page 1; `assign_page/4` clamps a
  # page that no longer exists.
  def update(%{__async_clients__: {:error, error}}, socket) do
    if OfflineGuard.lost?(error) do
      # Not an empty list: it is read again, by the guard once the outage is known.
      send_update_after(socket.assigns.myself, %{reload_clients: true}, @read_again_ms)
      {:ok, socket}
    else
      {:ok, assign(socket, :loading, false)}
    end
  end

  def update(%{__async_clients__: {:ok, clients}}, socket) do
    socket =
      socket
      |> assign(:all_clients, clients)
      |> Pagination.assign_page(:clients, clients, socket.assigns.clients_page)
      |> assign(:loading, false)
      |> assign_compiled_versions_licensed()

    {:ok, socket}
  end

  # Handle initial/normal updates from parent
  def update(%{id: id, tenant: tenant, current_user: current_user}, socket) do
    socket =
      socket
      |> assign(:id, id)
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign_compiled_versions_licensed()

    # Load clients async if tenant changed or first load
    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> assign(:loading, true)
        |> load_clients_async()
      else
        socket
      end

    {:ok, socket}
  end

  # A client is edited in a Workbench tab (`Workbench.ClientItem`). The key
  # names this page's tenant, so the Workbench keeps its own (`tenant: :key`).
  @impl true
  # Plan usage (spec 068 S6): read when the modal opens, not for every row,
  # since each read goes to the database and asks every node.
  def handle_event("show_usage", %{"id" => client_id}, socket) do
    %{tenant: tenant, current_user: current_user} = socket.assigns

    case Enum.find(socket.assigns.all_clients, &(&1.id == client_id)) do
      nil ->
        Logger.warning(
          "Client #{client_id} not found in tenant #{tenant.id} — cannot show its usage"
        )

        notify_parent({:error, "That client no longer exists"})
        {:noreply, socket}

      user ->
        plan = ClientUsage.get_plan(tenant.id, user.usage_plan_id, current_user)

        {:noreply,
         socket
         |> assign(:usage_user, user)
         |> assign(:usage_plan, plan)
         |> assign(:usage_site_names, ClientUsage.site_names(tenant.id, current_user))
         |> assign(:can_reset_usage, ClientUsage.can_reset?(current_user, tenant.id))
         |> load_usage()}
    end
  end

  def handle_event("show_access", %{"id" => client_id}, socket) do
    %{tenant: tenant, current_user: current_user} = socket.assigns

    case Enum.find(socket.assigns.all_clients, &(&1.id == client_id)) do
      nil ->
        Logger.warning(
          "Client #{client_id} not found in tenant #{tenant.id} — cannot show what it can run"
        )

        notify_parent({:error, "That client no longer exists"})
        {:noreply, socket}

      user ->
        {:noreply,
         socket
         |> assign(:access_user, user)
         |> assign(:client_access, ClientAccess.load(user, tenant.id, current_user))}
    end
  end

  def handle_event("close_access", _params, socket) do
    {:noreply, socket |> assign(:access_user, nil) |> assign(:client_access, nil)}
  end

  def handle_event("close_usage", _params, socket) do
    {:noreply, socket |> assign(:usage_user, nil) |> assign(:usage, nil)}
  end

  def handle_event("refresh_usage", _params, %{assigns: %{usage_user: nil}} = socket) do
    Logger.warning("Refresh usage pressed with no client's usage open")
    {:noreply, socket}
  end

  def handle_event("refresh_usage", _params, socket), do: {:noreply, load_usage(socket)}

  def handle_event("reset_usage", _params, %{assigns: %{usage_user: nil}} = socket) do
    Logger.warning("Reset usage pressed with no client's usage open")
    {:noreply, socket}
  end

  def handle_event("reset_usage", _params, socket) do
    %{tenant: tenant, current_user: current_user, usage_user: user} = socket.assigns

    if ClientUsage.can_reset?(current_user, tenant.id) do
      case ClientUsage.reset(tenant.id, ClientUsage.user_key(user.id)) do
        :ok ->
          notify_parent({:success, "Usage of #{user.display_name} reset"})
          {:noreply, load_usage(socket)}

        {:error, message} ->
          notify_parent({:error, message})
          {:noreply, socket}
      end
    else
      Logger.warning(
        "Refused to reset the usage of client #{user.id} in tenant #{tenant.id}: not a tenant admin"
      )

      notify_parent({:error, "Only a tenant admin may reset a client's usage"})
      {:noreply, socket}
    end
  end

  def handle_event("clients_page", %{"page" => page}, socket) do
    socket =
      Pagination.assign_page(
        socket,
        :clients,
        socket.assigns.all_clients,
        Pagination.parse_page(page)
      )

    {:noreply, socket}
  end

  def handle_event("toggle_client", %{"id" => client_id}, socket) do
    current_user = socket.assigns.current_user

    case get_client(client_id, socket.assigns.tenant.id, socket.assigns.current_user) do
      {:ok, client} ->
        new_status = !client.active

        case Client.update(client, %{active: new_status},
               actor: current_user,
               tenant: socket.assigns.tenant.id
             ) do
          {:ok, _} ->
            status_text = if new_status, do: "enabled", else: "disabled"
            socket = load_clients_async(socket)
            notify_parent({:success, "Client #{status_text} successfully"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to toggle client #{client_id}: #{inspect(error)}")
            notify_parent({:error, "Failed to update client status"})
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("delete_client", %{"id" => client_id}, socket) do
    current_user = socket.assigns.current_user

    case get_client(client_id, socket.assigns.tenant.id, socket.assigns.current_user) do
      {:ok, client} ->
        case Client.destroy(client, actor: current_user, tenant: socket.assigns.tenant.id) do
          :ok ->
            socket = load_clients_async(socket)
            notify_parent({:success, "Client deleted successfully"})
            {:noreply, socket}

          {:error, %Ash.Error.Invalid{errors: errors}} ->
            error_msg =
              case errors do
                [%{message: msg} | _] when is_binary(msg) -> msg
                _ -> "Cannot delete this client. Please disable it instead."
              end

            notify_parent({:error, error_msg})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to delete client #{client_id}: #{inspect(error)}")

            notify_parent(
              {:warning,
               "Cannot delete this client. Please disable it instead to preserve audit trail."}
            )

            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:clients_tab_notify, msg})
  end

  defp load_usage(socket) do
    %{tenant: tenant, usage_user: user, usage_plan: plan} = socket.assigns

    usage =
      if plan, do: ClientUsage.load(tenant.id, ClientUsage.user_key(user.id), plan), else: nil

    assign(socket, :usage, usage)
  end

  # How many token subjects each client of the tenant has, for the row's
  # summary.
  defp jwt_subject_counts(tenant_id, current_user) do
    ClientJwtSubject
    |> Ash.Query.select([:id, :client_id])
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, subjects} ->
        Enum.frequencies_by(subjects, & &1.client_id)

      {:error, error} ->
        Logger.error(
          "Failed to count the token subjects of tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  # Async loading using send_update to avoid blocking UI
  defp load_clients_async(socket) do
    OfflineGuard.needs_database!()

    component_module = __MODULE__
    component_id = socket.assigns.id
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    # Capture the parent LiveView PID for send_update/3
    parent_pid = self()

    Task.start(fn ->
      clients = fetch_clients(tenant, current_user)

      # send_update/3 required when calling from outside the LiveView process
      Phoenix.LiveView.send_update(parent_pid, component_module, %{
        id: component_id,
        __async_clients__: clients
      })
    end)

    assign(socket, :loading, true)
  end

  # Fetch clients with stats using efficient GROUP BY query
  defp fetch_clients(tenant, current_user) do
    query =
      Client
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.sort(display_name: :asc)
      |> Ash.Query.select([
        :id,
        :display_name,
        :username,
        :active,
        :auth_methods,
        :auth_match,
        :test_control_headers,
        :relay_client_address,
        :pipelines_may_act_as,
        :groups,
        :token_scopes,
        :allowed_networks,
        :all_reverse_sites,
        :reverse_site_ids,
        # The row offers Plan usage only for a client with a plan.
        :usage_plan_id,
        # The Environment column.
        :environment_id,
        :mock_version,
        :spy_version
      ])
      |> Ash.Query.load(ip_addresses: Ash.Query.select(ProxyIpAddress, [:id, :ip_address]))
      # Registered-certificate indicator (029): ids only — cheap, and the
      # row just needs "has any" plus a count.
      |> Ash.Query.load(client_certificates: Ash.Query.select(ProxyClientCertificate, [:id]))
      # API keys: ids only, for the row's key count.
      |> Ash.Query.load(api_keys: Ash.Query.select(ClientApiKey, [:id]))

    case Ash.read(query, actor: current_user, tenant: tenant.id) do
      {:ok, results} ->
        # Fetch stats for all clients in a single efficient query
        stats = fetch_client_stats(tenant.id)
        subject_counts = jwt_subject_counts(tenant.id, current_user)
        # Every environment, so a stored one the licence no longer covers
        # is named, marked (`EnvironmentTag.stored_label/2`).
        environments = EnvironmentTag.load(tenant.id, current_user)

        # Merge stats into clients
        results
        |> Enum.map(fn user ->
          user_stats = Map.get(stats, user.id, %{total_requests: 0, last_used_at: nil})

          user
          |> Map.put(:total_requests, user_stats.total_requests)
          |> Map.put(:last_used_at, user_stats.last_used_at)
          |> Map.put(:client_certificate_count, length(user.client_certificates || []))
          |> Map.put(:api_key_count, length(user.api_keys || []))
          |> Map.put(:jwt_subject_count, Map.get(subject_counts, user.id, 0))
          |> Map.put(
            :environment_label,
            EnvironmentTag.stored_label(environments, user.environment_id)
          )
        end)
        |> then(&{:ok, &1})

      {:error, error} ->
        Logger.error("Failed to load clients: #{inspect(error)}")
        {:error, error}
    end
  end

  # Efficient single query for all client stats (bounded to last 24 hours).
  # The PK (tenant_id, id) covers this query — UUIDv7 id encodes time,
  # so the id bound provides partition pruning.
  defp fetch_client_stats(tenant_id) do
    cutoff_id =
      UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -24, :hour))

    sql = """
    SELECT client_id, COUNT(*) as total_requests, MAX(requested_at) as last_used_at
    FROM http_exchanges
    WHERE tenant_id = $1 AND client_id IS NOT NULL
      AND id >= $2::uuid
      AND simulation_run_id IS NULL
    GROUP BY client_id
    """

    # Convert UUIDs to binary format for Postgrex — both `$1` and `$2` bind as
    # `uuid`, so Postgrex needs the 16-byte binary, not the string form.
    # (UUIDv7.from_datetime/1 returns a string, so cutoff_id must be dumped too.)
    {:ok, tenant_uuid_binary} = Ecto.UUID.dump(to_string(tenant_id))
    {:ok, cutoff_id_binary} = Ecto.UUID.dump(to_string(cutoff_id))

    case Alternera.Repo.query(sql, [tenant_uuid_binary, cutoff_id_binary]) do
      {:ok, %{rows: rows}} ->
        rows
        |> Enum.into(%{}, fn [client_id_binary, total_requests, last_used_at] ->
          # Convert binary UUID to string to match Ash model IDs
          {:ok, client_id} = Ecto.UUID.load(client_id_binary)
          {client_id, %{total_requests: total_requests, last_used_at: last_used_at}}
        end)

      {:error, error} ->
        Logger.error("Failed to fetch client stats: #{inspect(error)}")
        %{}
    end
  end

  defp format_auth_match(:all), do: "all of"
  defp format_auth_match(_), do: "any of"

  defp assign_compiled_versions_licensed(socket) do
    assign(
      socket,
      :compiled_versions_licensed?,
      Alternera.Licensing.feature_enabled?(:compiled_clients)
    )
  end

  defp any_lapsed_version_pins?(_users, true), do: false

  defp any_lapsed_version_pins?(users, false) do
    Enum.any?(users, &(lapsed_version_pins(&1, false) != []))
  end
end
