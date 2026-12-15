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
    ClientKeys,
    ProxyIpAddress
  }

  alias Alternera.Partition.UUIDv7
  alias Alternera.SSL.ProxyClientCertificate
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Live.Shared.Pagination
  alias AlterneraWeb.TenantShow.{ClientAccess, ClientForm, ClientUsage, UsagePlansTab}
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ClientItem

  import EnvironmentTag, only: [environment_tag: 1]

  import ClientForm,
    only: [
      add_ip_address: 5,
      api_key_expired?: 1,
      apply_certificate_selection: 5,
      count_client_certificates: 3,
      delete_ip_address: 3,
      format_auth_method: 1,
      format_datetime: 1,
      format_errors: 1,
      get_client: 3,
      ip_claim_refused_message: 0,
      keep_cert_ids: 2,
      lapsed_version_pins: 2,
      load_ip_addresses: 3,
      method_rows: 0,
      parse_auth_match: 1,
      parse_auth_methods: 1,
      parse_test_control_headers: 1,
      parse_version: 1,
      pin_version: 5,
      pinned_version_label: 1,
      relay_client_address_offered?: 2,
      selected_cert_ids: 1,
      selected_reverse_site_ids: 1,
      toggle_ip_address: 3,
      version_options: 2
    ]

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_clients, [])
      |> Pagination.assign_page(:clients, [], 1)
      |> assign(:loading, true)
      |> assign(:new_client, nil)
      |> assign(:show_proxy_password, false)
      |> assign(:show_create_client_modal, false)
      |> assign(:create_client_form, ClientForm.default_form())
      |> assign(:create_client_error, nil)
      |> assign(:editing_client, nil)
      |> assign(:edit_client_form, %{})
      |> assign(:edit_client_error, nil)
      |> assign(:editing_cert_count, 0)
      |> assign(:assignable_certificates, [])
      |> assign(
        :secure_ingress_licensed?,
        Alternera.Licensing.feature_enabled?(:secure_ingress)
      )
      |> assign(:managing_ip_user, nil)
      |> assign(:managing_ip_addresses, [])
      |> assign(:can_claim_ip, false)
      |> assign(:ip_error, nil)
      |> assign(:managing_keys_user, nil)
      |> assign(:managing_api_keys, [])
      |> assign(:managing_key_log, [])
      |> assign(:new_api_key, nil)
      |> assign(:api_key_error, nil)
      |> assign(:api_key_form, default_api_key_form())
      |> assign(:managing_jwt_subjects, [])
      |> assign(:trusted_issuers, [])
      |> assign(:jwt_subject_form, default_jwt_subject_form())
      |> assign(:jwt_subject_error, nil)
      |> assign(:reverse_sites, [])
      |> assign(:usage_plans, [])
      |> assign(:environments, [])
      |> assign(:usage_user, nil)
      |> assign(:access_user, nil)
      |> assign(:client_access, nil)
      |> assign(:usage_plan, nil)
      |> assign(:usage, nil)
      |> assign(:usage_site_names, %{})
      |> assign(:can_reset_usage, false)
      |> assign(:available_versions, %{})
      |> assign(:active_versions, %{})
      |> assign_compiled_versions_licensed()
      |> assign_secure_relay_licensed()
      |> assign(:can_grant_pipelines?, false)
      |> assign(:workbench?, Workbench.enabled?())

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
  def update(%{__async_clients__: clients}, socket) do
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
        |> assign_can_grant_pipelines()
        |> assign(:loading, true)
        |> load_version_data(tenant.id)
        |> load_clients_async()
      else
        socket
      end

    {:ok, socket}
  end

  # With the Workbench on, a client is edited in a Workbench tab
  # (`Workbench.ClientItem`) instead of the modals below, which stay for
  # a Workbench switched off. The key names this page's tenant, so the
  # Workbench keeps its own (`tenant: :key`).
  @impl true
  def handle_event(
        "show_create_client_modal",
        _params,
        %{assigns: %{workbench?: true}} = socket
      ),
      do: {:noreply, open_editor(socket, :new)}

  def handle_event(
        "show_edit_client_modal",
        %{"id" => client_id},
        %{assigns: %{workbench?: true}} = socket
      ),
      do: {:noreply, open_editor(socket, client_id)}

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

  def handle_event("show_create_client_modal", _params, socket) do
    socket =
      socket
      |> assign_secure_relay_licensed()
      |> assign_can_grant_pipelines()
      |> assign_reverse_sites()
      |> assign_usage_plans()
      |> assign_environments()
      |> assign(:show_create_client_modal, true)
      |> assign(:create_client_form, ClientForm.default_form())
      |> assign(:create_client_error, nil)
      |> assign(
        :assignable_certificates,
        offerable_certificates(socket, nil)
      )

    {:noreply, socket}
  end

  def handle_event("hide_create_client_modal", _params, socket) do
    {:noreply, assign(socket, :show_create_client_modal, false)}
  end

  def handle_event(
        "update_create_client_form",
        %{"create_client_form" => form_params},
        socket
      ) do
    socket = assign(socket, :create_client_form, form_params)
    {:noreply, socket}
  end

  def handle_event(
        "create_client",
        %{"create_client_form" => %{"display_name" => display_name} = form_params},
        socket
      ) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    auth_methods = parse_auth_methods(form_params)
    auth_match = parse_auth_match(form_params["auth_match"])

    if auth_methods == [] do
      socket =
        socket
        |> assign(:create_client_form, form_params)
        |> assign(:create_client_error, "Select at least one authentication method")

      {:noreply, socket}
    else
      case Client.create(
             Map.merge(
               %{
                 tenant_id: tenant.id,
                 display_name: display_name,
                 auth_methods: auth_methods,
                 auth_match: auth_match,
                 test_control_headers: parse_test_control_headers(form_params),
                 active: true
               },
               ClientForm.changes(
                 form_params,
                 socket.assigns.can_grant_pipelines?,
                 socket.assigns.usage_plans
               )
             ),
             actor: current_user,
             tenant: tenant.id
           ) do
        {:ok, client} ->
          # Bind the certificates picked in the modal. This is the whole point
          # of the cert-first flow: the client is created already able to
          # authenticate, instead of being useless until someone remembers to
          # go back and attach a certificate.
          if :client_cert in auth_methods do
            apply_certificate_selection(
              socket.assigns.assignable_certificates,
              selected_cert_ids(form_params),
              client.id,
              tenant.id,
              current_user
            )
          end

          new_client = %{
            id: client.id,
            username: client.username,
            password: client.__metadata__[:plaintext_password],
            display_name: client.display_name,
            auth_methods: client.auth_methods,
            auth_match: client.auth_match,
            message: credentials_message(client.auth_methods, :created)
          }

          socket =
            socket
            |> assign(:show_create_client_modal, false)
            |> assign(:new_client, new_client)
            |> assign(:show_proxy_password, false)
            |> load_clients_async()

          notify_parent({:success, "Client created successfully"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to create client: #{inspect(error)}")

          socket =
            socket
            |> assign(:create_client_form, form_params)
            |> assign(:create_client_error, format_errors(error))

          {:noreply, socket}
      end
    end
  end

  def handle_event("show_edit_client_modal", %{"id" => client_id}, socket) do
    tenant_id = socket.assigns.tenant.id
    current_user = socket.assigns.current_user

    case get_client(client_id, tenant_id, current_user) do
      {:ok, client} ->
        form = ClientForm.form_for(client)

        assignable = offerable_certificates(socket, client.id)

        socket =
          socket
          |> assign_secure_relay_licensed()
          |> assign_can_grant_pipelines()
          |> assign_reverse_sites()
          |> assign_usage_plans()
          |> assign_environments()
          |> assign(:editing_client, client)
          # Certificates already bound to this client start checked, so saving
          # without touching them is a no-op rather than a mass unbind.
          |> assign(
            :edit_client_form,
            Map.put(
              form,
              "cert_ids",
              assignable |> Enum.filter(& &1.assigned?) |> Enum.map(& &1.id)
            )
          )
          |> assign(:edit_client_error, nil)
          |> assign(:assignable_certificates, assignable)
          |> assign(
            :editing_cert_count,
            count_client_certificates(client.id, tenant_id, current_user)
          )

        {:noreply, socket}

      {:error, :not_found} ->
        Logger.warning(
          "Client #{client_id} not found for tenant #{tenant_id} — cannot open the edit modal"
        )

        notify_parent({:error, "That client no longer exists"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to load client #{client_id} for editing: #{inspect(error)}")

        notify_parent({:error, "Could not open the client for editing"})
        {:noreply, socket}
    end
  end

  def handle_event("hide_edit_client_modal", _params, socket) do
    socket =
      socket
      |> assign(:editing_client, nil)
      |> assign(:edit_client_form, %{})
      |> assign(:edit_client_error, nil)

    {:noreply, socket}
  end

  def handle_event(
        "update_edit_client_form",
        %{"edit_client_form" => form_params},
        socket
      ) do
    {:noreply,
     assign(
       socket,
       :edit_client_form,
       keep_cert_ids(form_params, socket.assigns.edit_client_form)
     )}
  end

  def handle_event(
        "update_client_auth",
        %{"edit_client_form" => %{"display_name" => display_name} = form_params},
        socket
      ) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    client = socket.assigns.editing_client
    auth_methods = parse_auth_methods(form_params)
    auth_match = parse_auth_match(form_params["auth_match"])

    cond do
      is_nil(client) ->
        {:noreply, socket}

      auth_methods == [] ->
        socket =
          socket
          |> assign(:edit_client_form, form_params)
          |> assign(:edit_client_error, "Select at least one authentication method")

        {:noreply, socket}

      true ->
        case Client.update(
               client,
               Map.merge(
                 %{
                   display_name: display_name,
                   auth_methods: auth_methods,
                   auth_match: auth_match,
                   test_control_headers: parse_test_control_headers(form_params)
                 },
                 ClientForm.changes(
                   form_params,
                   socket.assigns.can_grant_pipelines?,
                   socket.assigns.usage_plans
                 )
               ),
               actor: current_user,
               tenant: tenant.id
             ) do
          {:ok, updated} ->
            # Bind/release the certificates ticked in the modal. Dropping
            # :client_cert releases them all — leaving a certificate pointing
            # at a client who can no longer present one is just confusing.
            apply_certificate_selection(
              socket.assigns.assignable_certificates,
              if(:client_cert in auth_methods, do: selected_cert_ids(form_params), else: []),
              updated.id,
              tenant.id,
              current_user
            )

            # When the update newly enabled password auth, a password was
            # minted — surface it exactly once like the create flow does.
            socket =
              case updated.__metadata__[:plaintext_password] do
                nil ->
                  socket

                password ->
                  socket
                  |> assign(:new_client, %{
                    id: updated.id,
                    username: updated.username,
                    password: password,
                    display_name: updated.display_name,
                    auth_methods: updated.auth_methods,
                    auth_match: updated.auth_match,
                    message: credentials_message(updated.auth_methods, :password_enabled)
                  })
                  |> assign(:show_proxy_password, false)
              end

            socket =
              socket
              |> assign(:editing_client, nil)
              |> assign(:edit_client_form, %{})
              |> assign(:edit_client_error, nil)
              |> load_clients_async()

            notify_parent({:success, "Client updated successfully"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to update client #{client.id}: #{inspect(error)}")

            socket =
              socket
              |> assign(:edit_client_form, form_params)
              |> assign(:edit_client_error, format_errors(error))

            {:noreply, socket}
        end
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

  def handle_event("close_new_client", _params, socket) do
    {:noreply, assign(socket, :new_client, nil)}
  end

  def handle_event("toggle_proxy_password", _params, socket) do
    {:noreply, assign(socket, :show_proxy_password, !socket.assigns.show_proxy_password)}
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

  def handle_event("regenerate_proxy_password", %{"id" => client_id}, socket) do
    current_user = socket.assigns.current_user

    case get_client(client_id, socket.assigns.tenant.id, socket.assigns.current_user) do
      {:ok, %{auth_methods: auth_methods} = client} when is_list(auth_methods) ->
        if :password in auth_methods do
          regenerate_proxy_password(socket, client, client_id, current_user)
        else
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event(
        "update_user_version",
        %{"user-id" => user_id, "type" => type, "version" => version_str},
        socket
      ) do
    version = parse_version(version_str)
    tenant_id = socket.assigns.tenant.id
    current_user = socket.assigns.current_user

    # Only PINNING a version is licensed — clearing the pin (version nil =
    # tenant default) reverts to the free-tier default and must stay possible
    # after a license lapse (`ClientForm.pin_version/5`).
    with {:ok, client} <- get_client(user_id, tenant_id, current_user),
         :ok <- pin_version(client, type, version, tenant_id, current_user) do
      notify_parent({:success, "#{String.capitalize(type)} version updated"})
      {:noreply, load_clients_async(socket)}
    else
      {:error, :unlicensed} ->
        notify_parent({:error, "Compiled client versions are not available"})
        {:noreply, socket}

      {:error, :not_found} ->
        Logger.warning("Client #{user_id} not found for a version pin in tenant #{tenant_id}")
        {:noreply, socket}

      {:error, error} ->
        Logger.error(
          "Failed to update the #{type} version of client #{user_id}: #{inspect(error)}"
        )

        notify_parent({:error, "Failed to update version"})
        {:noreply, socket}
    end
  end

  def handle_event("manage_ip_addresses", %{"id" => client_id}, socket) do
    case get_client(client_id, socket.assigns.tenant.id, socket.assigns.current_user) do
      {:ok, client} ->
        ip_addresses =
          load_ip_addresses(
            client.id,
            socket.assigns.tenant.id,
            socket.assigns.current_user
          )

        {:noreply,
         socket
         |> assign(:managing_ip_user, client)
         |> assign(:managing_ip_addresses, ip_addresses)
         |> assign(:can_claim_ip, can_claim_ip?(socket, client))
         |> assign(:ip_error, nil)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("close_ip_management", _params, socket) do
    {:noreply,
     socket
     |> assign(:managing_ip_user, nil)
     |> assign(:managing_ip_addresses, [])
     |> assign(:can_claim_ip, false)
     |> assign(:ip_error, nil)}
  end

  def handle_event("clear_ip_error", _params, socket) do
    {:noreply, assign(socket, :ip_error, nil)}
  end

  def handle_event("add_ip_address", params, socket) do
    client_id = params["client-id"]
    %{tenant: tenant, current_user: user} = socket.assigns

    case add_ip_address(client_id, tenant.id, user, params["ip"], params["description"]) do
      :ok ->
        ip_addresses = load_ip_addresses(client_id, tenant.id, user)
        socket = load_clients_async(socket)
        notify_parent({:success, "IP address added successfully"})

        {:noreply,
         socket
         |> assign(:managing_ip_addresses, ip_addresses)
         |> assign(:ip_error, nil)}

      {:error, message} ->
        {:noreply, assign(socket, :ip_error, message)}
    end
  end

  def handle_event("toggle_ip_address", %{"id" => ip_id}, socket) do
    case toggle_ip_address(
           ip_id,
           socket.assigns.managing_ip_addresses,
           socket.assigns.current_user
         ) do
      {:ok, _} ->
        ip_addresses =
          load_ip_addresses(
            socket.assigns.managing_ip_user.id,
            socket.assigns.tenant.id,
            socket.assigns.current_user
          )

        socket = load_clients_async(socket)

        notify_parent({:success, "IP address status updated"})

        {:noreply,
         socket
         |> assign(:managing_ip_addresses, ip_addresses)}

      {:error, error} ->
        Logger.error("Failed to toggle IP address #{ip_id}: #{inspect(error)}")
        notify_parent({:error, "Failed to update IP address"})
        {:noreply, socket}
    end
  end

  def handle_event("delete_ip_address", %{"id" => ip_id}, socket) do
    case delete_ip_address(
           ip_id,
           socket.assigns.managing_ip_addresses,
           socket.assigns.current_user
         ) do
      {:ok, _} ->
        ip_addresses =
          load_ip_addresses(
            socket.assigns.managing_ip_user.id,
            socket.assigns.tenant.id,
            socket.assigns.current_user
          )

        socket = load_clients_async(socket)

        notify_parent({:success, "IP address deleted successfully"})

        {:noreply,
         socket
         |> assign(:managing_ip_addresses, ip_addresses)}

      {:error, error} ->
        Logger.error("Failed to delete IP address #{ip_id}: #{inspect(error)}")
        notify_parent({:error, "Failed to delete IP address"})
        {:noreply, socket}
    end
  end

  # API keys of one client, in a modal like the IP addresses above.
  def handle_event("manage_api_keys", %{"id" => client_id}, socket) do
    tenant_id = socket.assigns.tenant.id
    current_user = socket.assigns.current_user

    case get_client(client_id, tenant_id, current_user) do
      {:ok, client} ->
        {:noreply,
         socket
         |> assign(:managing_keys_user, client)
         |> assign(
           :managing_api_keys,
           ClientForm.load_api_keys(client.id, tenant_id, current_user)
         )
         |> assign(:managing_key_log, key_log(client.id, tenant_id, current_user))
         |> assign(:new_api_key, nil)
         |> assign(:api_key_error, nil)
         |> assign(:api_key_form, default_api_key_form())
         |> assign(
           :managing_jwt_subjects,
           ClientForm.load_jwt_subjects(client.id, tenant_id, current_user)
         )
         |> assign(:trusted_issuers, ClientForm.load_trusted_issuers(tenant_id, current_user))
         |> assign(:jwt_subject_form, default_jwt_subject_form())
         |> assign(:jwt_subject_error, nil)}

      {:error, error} ->
        Logger.warning(
          "Could not open the API keys of client #{client_id} in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        notify_parent({:error, "Could not open the API keys of that client"})
        {:noreply, socket}
    end
  end

  # Closing drops the plaintext of a key just created: it is shown once.
  def handle_event("close_api_keys", _params, socket) do
    {:noreply,
     socket
     |> assign(:managing_keys_user, nil)
     |> assign(:managing_api_keys, [])
     |> assign(:managing_key_log, [])
     |> assign(:new_api_key, nil)
     |> assign(:api_key_error, nil)
     |> assign(:api_key_form, default_api_key_form())
     |> assign(:managing_jwt_subjects, [])
     |> assign(:jwt_subject_form, default_jwt_subject_form())
     |> assign(:jwt_subject_error, nil)}
  end

  def handle_event("dismiss_new_api_key", _params, socket) do
    {:noreply, assign(socket, :new_api_key, nil)}
  end

  def handle_event("update_api_key_form", %{"api_key" => params}, socket) do
    {:noreply, assign(socket, :api_key_form, params)}
  end

  def handle_event("create_api_key", %{"api_key" => params}, socket) do
    client = socket.assigns.managing_keys_user

    if is_nil(client),
      do: {:noreply, socket},
      else: create_api_key(socket, client, params)
  end

  def handle_event("toggle_api_key", %{"id" => key_id}, socket) do
    with {:ok, key} <- find_api_key(socket, key_id),
         {:ok, _updated} <-
           ClientApiKey.update(key, %{active: !key.active},
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant.id
           ) do
      notify_parent(
        {:success, if(key.active, do: "API key turned off", else: "API key turned on")}
      )

      {:noreply, reload_api_keys(socket)}
    else
      {:error, error} ->
        Logger.error("Failed to turn API key #{key_id} on or off: #{inspect(error)}")
        notify_parent({:error, "Failed to update the API key"})
        {:noreply, socket}
    end
  end

  def handle_event("delete_api_key", %{"id" => key_id}, socket) do
    with {:ok, key} <- find_api_key(socket, key_id),
         :ok <-
           ClientApiKey.destroy(key,
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant.id
           ) do
      notify_parent({:success, "API key deleted"})

      socket =
        case socket.assigns.new_api_key do
          %{id: ^key_id} -> assign(socket, :new_api_key, nil)
          _ -> socket
        end

      {:noreply, socket |> reload_api_keys() |> load_clients_async()}
    else
      {:error, error} ->
        Logger.error("Failed to delete API key #{key_id}: #{inspect(error)}")
        notify_parent({:error, "Failed to delete the API key"})
        {:noreply, socket}
    end
  end

  # Token subjects of the same client, in the same modal: a JWT from a
  # trusted issuer whose subject claim is the subject signs in as this client.
  def handle_event("update_jwt_subject_form", %{"jwt_subject" => params}, socket) do
    {:noreply, assign(socket, :jwt_subject_form, params)}
  end

  def handle_event("create_jwt_subject", %{"jwt_subject" => params}, socket) do
    client = socket.assigns.managing_keys_user

    if is_nil(client),
      do: {:noreply, socket},
      else: create_jwt_subject(socket, client, params)
  end

  def handle_event("delete_jwt_subject", %{"id" => subject_id}, socket) do
    with {:ok, subject} <- find_jwt_subject(socket, subject_id),
         :ok <-
           ClientJwtSubject.destroy(subject,
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant.id
           ) do
      notify_parent({:success, "Token subject removed"})
      {:noreply, socket |> reload_jwt_subjects() |> load_clients_async()}
    else
      {:error, error} ->
        Logger.error("Failed to remove token subject #{subject_id}: #{inspect(error)}")
        notify_parent({:error, "Failed to remove the token subject"})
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

  # Whether the modal offers the Add IP inputs (`ClientForm.can_claim_ip?/3`).
  # Asked once when the modal opens (the single-tenant check counts tenants),
  # never per render.
  defp can_claim_ip?(socket, client) do
    %{current_user: user, tenant: tenant} = socket.assigns
    ClientForm.can_claim_ip?(user, tenant.id, client.id)
  end

  defp regenerate_proxy_password(socket, client, client_id, current_user) do
    case Client.regenerate(client, actor: current_user) do
      {:ok, updated_client} ->
        # Reveal through the SAME assign the template renders (and that
        # "close_new_client" clears) — a regenerate that only toasted
        # "success" invalidated the old password while showing nobody the
        # new one, and left the plaintext sitting in an unrendered assign
        # for the life of the LiveView.
        socket =
          socket
          |> assign(:new_client, %{
            id: updated_client.id,
            username: updated_client.username,
            password: updated_client.__metadata__[:plaintext_password],
            display_name: updated_client.display_name,
            auth_methods: updated_client.auth_methods,
            auth_match: updated_client.auth_match,
            message: credentials_message(updated_client.auth_methods, :regenerated)
          })
          |> assign(:show_proxy_password, false)
          |> load_clients_async()

        notify_parent({:success, "Password regenerated successfully"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to regenerate password for client #{client_id}: #{inspect(error)}")

        notify_parent({:error, "Failed to regenerate password"})
        {:noreply, socket}
    end
  end

  # The tenant's usage plans, offered by the Usage plan field. Read when a
  # modal opens, so a plan made in the Usage plans section shows at the next
  # open.
  defp assign_usage_plans(socket) do
    assign(
      socket,
      :usage_plans,
      ClientForm.load_usage_plans(socket.assigns.tenant.id, socket.assigns.current_user)
    )
  end

  # The environments the Environment field offers (`EnvironmentTag.stages/2`:
  # every one with the licence, else the built-in Saved one). Read when a
  # modal opens, so one made on the Environments page shows at the next
  # open.
  defp assign_environments(socket) do
    assign(
      socket,
      :environments,
      EnvironmentTag.stages(socket.assigns.tenant.id, socket.assigns.current_user)
    )
  end

  # The tenant's reverse sites, offered by the Reverse sites field. Read when
  # a modal opens.
  defp assign_reverse_sites(socket) do
    assign(
      socket,
      :reverse_sites,
      ClientForm.load_reverse_sites(socket.assigns.tenant.id, socket.assigns.current_user)
    )
  end

  defp default_api_key_form, do: %{"name" => "", "expires_on" => ""}

  defp default_jwt_subject_form, do: %{"trusted_issuer_id" => "", "subject" => ""}

  defp create_jwt_subject(socket, client, params) do
    %{tenant: tenant, current_user: user, trusted_issuers: issuers} = socket.assigns

    case ClientForm.create_jwt_subject(client.id, tenant.id, user, issuers, params) do
      :ok ->
        notify_parent({:success, "Token subject added"})

        {:noreply,
         socket
         |> assign(:jwt_subject_error, nil)
         |> assign(:jwt_subject_form, %{
           default_jwt_subject_form()
           | "trusted_issuer_id" => params["trusted_issuer_id"] || ""
         })
         |> reload_jwt_subjects()
         |> load_clients_async()}

      {:error, message} ->
        {:noreply,
         socket
         |> assign(:jwt_subject_form, params)
         |> assign(:jwt_subject_error, message)}
    end
  end

  defp reload_jwt_subjects(socket) do
    case socket.assigns.managing_keys_user do
      nil ->
        socket

      user ->
        assign(
          socket,
          :managing_jwt_subjects,
          ClientForm.load_jwt_subjects(
            user.id,
            socket.assigns.tenant.id,
            socket.assigns.current_user
          )
        )
    end
  end

  # Only a subject in the open modal's list can be removed, so a crafted id
  # of another client's subject does nothing.
  defp find_jwt_subject(socket, subject_id) do
    case Enum.find(socket.assigns.managing_jwt_subjects, &(&1.id == subject_id)) do
      nil -> {:error, :not_found}
      subject -> {:ok, subject}
    end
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

  defp create_api_key(socket, client, params) do
    %{tenant: tenant, current_user: user} = socket.assigns

    case ClientForm.create_api_key(client.id, tenant.id, user, params) do
      {:ok, new_key} ->
        notify_parent({:success, "API key created"})

        {:noreply,
         socket
         |> assign(:new_api_key, new_key)
         |> assign(:api_key_error, nil)
         |> assign(:api_key_form, default_api_key_form())
         |> reload_api_keys()
         |> load_clients_async()}

      {:error, message} ->
        {:noreply, socket |> assign(:api_key_form, params) |> assign(:api_key_error, message)}
    end
  end

  defp reload_api_keys(socket) do
    case socket.assigns.managing_keys_user do
      nil ->
        socket

      user ->
        socket
        |> assign(
          :managing_api_keys,
          ClientForm.load_api_keys(
            user.id,
            socket.assigns.tenant.id,
            socket.assigns.current_user
          )
        )
        |> assign(
          :managing_key_log,
          key_log(user.id, socket.assigns.tenant.id, socket.assigns.current_user)
        )
    end
  end

  # What happened with the client's keys, as the person who handles them
  # sees it (`Accounts.ClientKeys.log/4`); empty when it cannot be read.
  defp key_log(client_id, tenant_id, actor) do
    case ClientKeys.log(tenant_id, client_id, actor, 20) do
      {:ok, log} -> log
      {:error, _error} -> []
    end
  end

  # Only a key in the open modal's list can be changed, so a crafted id of
  # another client's key does nothing.
  defp find_api_key(socket, key_id) do
    case Enum.find(socket.assigns.managing_api_keys, &(&1.id == key_id)) do
      nil -> {:error, :not_found}
      key -> {:ok, key}
    end
  end

  # Whether the current user may change `pipelines_may_act_as`
  # (`ClientForm.can_grant_pipelines?/2`). Read when the tenant is first
  # set and again each time a modal opens.
  defp assign_can_grant_pipelines(socket) do
    %{current_user: user, tenant: tenant} = socket.assigns
    assign(socket, :can_grant_pipelines?, ClientForm.can_grant_pipelines?(user, tenant.id))
  end

  defp credentials_message(auth_methods, :created) do
    cond do
      :password in auth_methods ->
        "Client created! Save these credentials - the password won't be shown again."

      :api_key in auth_methods ->
        "Client created! Create an API key for it on its row to sign in at reverse sites."

      true ->
        "Client created! Password authentication is not enabled for this client."
    end
  end

  defp credentials_message(_auth_methods, :password_enabled) do
    "Password authentication enabled! Save these credentials - the password won't be shown again."
  end

  defp credentials_message(_auth_methods, :regenerated) do
    "Password regenerated! Save these credentials - the password won't be shown again."
  end

  defp offerable_certificates(socket, client_id) do
    ClientForm.offerable_certificates(
      socket.assigns.secure_ingress_licensed?,
      socket.assigns.tenant.id,
      socket.assigns.current_user,
      client_id
    )
  end

  defp load_version_data(socket, tenant_id) do
    assign(socket, ClientForm.version_data(tenant_id))
  end

  # Async loading using send_update to avoid blocking UI
  defp load_clients_async(socket) do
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
        Enum.map(results, fn user ->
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

      {:error, error} ->
        Logger.error("Failed to load clients: #{inspect(error)}")
        []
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

  # Summary line for the one-time credentials box, e.g. "Password" or
  # "all of: Password + Cert".
  defp format_auth_summary([], _match), do: "None (signs in nowhere)"
  defp format_auth_summary([method], _match), do: format_auth_method(method)

  defp format_auth_summary(methods, match) when is_list(methods) do
    "#{format_auth_match(match)}: " <> Enum.map_join(methods, " + ", &format_auth_method/1)
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true
  attr :cert_count, :integer, default: 0
  attr :assignable_certificates, :list, default: []
  attr :selected_cert_ids, :list, default: []

  # How the client proves who it is, at both doors (`Accounts.SignInMethods`),
  # and how the methods combine, for the create and edit modals. Each
  # checkbox is paired with a hidden "false" input so unchecked boxes still
  # submit a value.
  defp auth_methods_fields(assigns) do
    assigns = assign(assigns, :rows, method_rows())

    ~H"""
    <div id={"#{@id_prefix}_sign_in"}>
      <span class="block text-sm font-medium text-gray-700 dark:text-gray-300">
        How this client signs in <span class="text-red-600 dark:text-red-300">*</span>
      </span>
      <p id={"#{@id_prefix}_methods_hint"} class="mt-0.5 text-xs text-gray-500 dark:text-gray-300">
        What proves who the client is. Each door checks the methods it can.
      </p>
      <div class="mt-2 space-y-2">
        <%= for {key, method, label, where} <- @rows do %>
          <div>
            <label class="flex items-center gap-2">
              <input type="hidden" name={"#{@name}[#{key}]"} value="false" />
              <input
                type="checkbox"
                id={"#{@id_prefix}_#{key}"}
                name={"#{@name}[#{key}]"}
                value="true"
                checked={@form[key] == "true"}
                class="alternera-check"
              />
              <span class="text-sm text-gray-700 dark:text-gray-300">{label}</span>
            </label>
            <p
              id={"#{@id_prefix}_#{key}_hint"}
              class="ml-6 text-xs text-gray-500 dark:text-gray-300"
            >
              {where}
            </p>
          </div>
        <% end %>
      </div>
    </div>

    <div>
      <span class="block text-sm font-medium text-gray-700 dark:text-gray-300">
        Method Matching
      </span>
      <div class="mt-2 space-y-2">
        <label class="flex items-center gap-2">
          <input
            type="radio"
            id={"#{@id_prefix}_auth_match_any"}
            name={"#{@name}[auth_match]"}
            value="any"
            checked={@form["auth_match"] != "all"}
            class="alternera-radio"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">Any ticked method (OR)</span>
        </label>
        <label class="flex items-center gap-2">
          <input
            type="radio"
            id={"#{@id_prefix}_auth_match_all"}
            name={"#{@name}[auth_match]"}
            value="all"
            checked={@form["auth_match"] == "all"}
            class="alternera-radio"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">All ticked methods (AND)</span>
        </label>
      </div>
      <p id={"#{@id_prefix}_auth_match_hint"} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
        Per door: Any lets one method that door checks sign the client in; All asks for every
        ticked method that door checks. An API key and an issuer's token share a header, so
        under All either one counts.
      </p>
    </div>

    <%= if @form["method_client_cert"] == "true" do %>
      <div id={"#{@id_prefix}-certificates"}>
        <span class="block text-sm font-medium text-gray-700 dark:text-gray-300">
          Certificates for this client
        </span>
        <%= if @assignable_certificates == [] do %>
          <p
            id={"#{@id_prefix}-no-cert-warning"}
            class="mt-2 text-xs text-amber-600 dark:text-amber-400"
          >
            No certificate available to assign — this client cannot authenticate this way
            yet. Register or generate one in the Access Certificates section above, then
            come back and select it here.
          </p>
        <% else %>
          <div class="mt-2 space-y-2">
            <%!-- Says the picker was drawn, so none ticked releases them all. --%>
            <input type="hidden" name={"#{@name}[cert_ids][]"} value="" />
            <label :for={cert <- @assignable_certificates} class="flex items-center gap-2">
              <input
                type="checkbox"
                id={"#{@id_prefix}_cert_#{cert.id}"}
                name={"#{@name}[cert_ids][]"}
                value={cert.id}
                checked={cert.id in @selected_cert_ids}
                class="alternera-check"
              />
              <span class="text-sm text-gray-700 dark:text-gray-300">{cert.name}</span>
              <span :if={cert.assigned?} class="text-xs text-gray-500 dark:text-gray-300">
                (currently assigned)
              </span>
            </label>
          </div>
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Unassigned certificates, plus any already assigned to this client. Unchecking one
            releases it for another client; it is not deleted.
          </p>
        <% end %>
      </div>
    <% end %>
    <%= if @form["method_client_cert"] == "true" and @form["auth_match"] == "all" do %>
      <p id={"#{@id_prefix}-tls-only-note"} class="text-xs text-gray-500 dark:text-gray-300">
        Note: with "all" matching and a client certificate required, this client can
        only connect over TLS to the proxy port.
      </p>
    <% end %>
    """
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true

  # The test-control opt-in of the create and edit modals. Paired with a
  # hidden "false" input like the method checkboxes, so an unticked box still
  # submits a value.
  defp test_control_headers_field(assigns) do
    ~H"""
    <div id={"#{@id_prefix}_test_control_headers_field"}>
      <div class="flex items-center gap-2">
        <input type="hidden" name={"#{@name}[test_control_headers]"} value="false" />
        <input
          type="checkbox"
          id={"#{@id_prefix}_test_control_headers"}
          name={"#{@name}[test_control_headers]"}
          value="true"
          checked={@form["test_control_headers"] == "true"}
          class="alternera-check"
        />
        <label
          for={"#{@id_prefix}_test_control_headers"}
          class="text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          Test-control headers
        </label>
      </div>
      <p
        id={"#{@id_prefix}_test_control_headers_hint"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300"
      >
        {test_control_headers_hint()}
      </p>
    </div>
    """
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true

  # The pipelines grant of the create and edit modals, in the same form as the
  # test-control box above. The call sites render it for tenant admins only
  # (`@can_grant_pipelines?`).
  defp pipelines_may_act_as_field(assigns) do
    ~H"""
    <div id={"#{@id_prefix}_pipelines_may_act_as_field"}>
      <div class="flex items-center gap-2">
        <input type="hidden" name={"#{@name}[pipelines_may_act_as]"} value="false" />
        <input
          type="checkbox"
          id={"#{@id_prefix}_pipelines_may_act_as"}
          name={"#{@name}[pipelines_may_act_as]"}
          value="true"
          checked={@form["pipelines_may_act_as"] == "true"}
          class="alternera-check"
        />
        <label
          for={"#{@id_prefix}_pipelines_may_act_as"}
          class="text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          Pipelines may act as this client
        </label>
      </div>
      <p
        id={"#{@id_prefix}_pipelines_may_act_as_hint"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300"
      >
        {pipelines_may_act_as_hint()}
      </p>
    </div>
    """
  end

  defp pipelines_may_act_as_hint do
    "Lets a pipeline's Request step call the forward side as this client. " <>
      "Forward-side pipelines matched on this client add the called service's credentials."
  end

  defp test_control_headers_hint do
    "Lets this client's requests create, update and delete tests with the " <>
      "ALTERNERA-TEST-* headers."
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true

  # The Groups field of the create and edit modals: comma-separated names,
  # parsed by `parse_groups/1` on submit.
  defp groups_field(assigns) do
    ~H"""
    <div id={"#{@id_prefix}_groups_field"}>
      <label
        for={"#{@id_prefix}_groups"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300"
      >
        Groups
      </label>
      <input
        type="text"
        id={"#{@id_prefix}_groups"}
        name={"#{@name}[groups]"}
        value={@form["groups"]}
        class="alternera-input mt-1 block w-full font-mono"
        placeholder="e.g., billing, partners"
        autocomplete="off"
        aria-describedby={"#{@id_prefix}_groups_hint"}
      />
      <p id={"#{@id_prefix}_groups_hint"} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
        {groups_hint()}
      </p>
    </div>
    """
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true

  # The Token scopes field of the create and edit modals.
  defp token_scopes_field(assigns) do
    ~H"""
    <div id={"#{@id_prefix}_token_scopes_field"}>
      <label
        for={"#{@id_prefix}_token_scopes"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300"
      >
        Token scopes
      </label>
      <input
        type="text"
        id={"#{@id_prefix}_token_scopes"}
        name={"#{@name}[token_scopes]"}
        value={@form["token_scopes"]}
        class="alternera-input mt-1 block w-full font-mono"
        placeholder="e.g., orders:read orders:write"
        autocomplete="off"
        aria-describedby={"#{@id_prefix}_token_scopes_hint"}
      />
      <p
        id={"#{@id_prefix}_token_scopes_hint"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300"
      >
        The scopes the tenant's token endpoint may grant this client, separated by spaces or
        commas; a token request that names none gets them all. At most 32, without quotes or
        backslashes.
      </p>
    </div>
    """
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true

  # The Only from field (`allowed_networks`) of the create and edit modals.
  defp allowed_networks_field(assigns) do
    ~H"""
    <div id={"#{@id_prefix}_allowed_networks_field"}>
      <label
        for={"#{@id_prefix}_allowed_networks"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300"
      >
        Only from
      </label>
      <input
        type="text"
        id={"#{@id_prefix}_allowed_networks"}
        name={"#{@name}[allowed_networks]"}
        value={@form["allowed_networks"]}
        class="alternera-input mt-1 block w-full font-mono"
        placeholder="e.g., 203.0.113.0/24, 2001:db8::/32"
        autocomplete="off"
        aria-describedby={"#{@id_prefix}_allowed_networks_hint"}
      />
      <p
        id={"#{@id_prefix}_allowed_networks_hint"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300"
      >
        Where this client may call from, whatever signed it in: a request from anywhere else
        is refused, with 403 at a reverse site and 407 on the forward proxy port. Empty:
        from anywhere. IP addresses or CIDR blocks, separated by
        commas or spaces; at most 32. Never signs anyone in; several clients may share a
        network.
      </p>
    </div>
    """
  end

  defp groups_hint do
    "Comma-separated. A pipeline's Client group condition matches requests from clients " <>
      "in the group it names. Each name: lower-case letters, digits, '.', '_' and '-', " <>
      "starting with a letter or digit, up to 64 characters; at most 32 groups."
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true
  attr :reverse_sites, :list, required: true

  # Where the client's API keys sign in, in the create and edit modals. Both inputs
  # have a hidden partner ("false", and "" for the list) so that unticking
  # submits a value; `reverse_sites_change/1` drops the "". The site list is
  # hidden, not removed, while "All reverse sites" is ticked, so the sites
  # picked before stay in the submit.
  defp reverse_sites_field(assigns) do
    assigns = assign(assigns, :selected_ids, selected_reverse_site_ids(assigns.form))

    ~H"""
    <div id={"#{@id_prefix}_reverse_sites_field"}>
      <span class="block text-sm font-medium text-gray-700 dark:text-gray-300">
        Reverse sites
      </span>
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
        Where this client's API keys sign in. A site asks for sign-in in its own settings.
      </p>
      <label class="mt-2 flex items-center gap-2">
        <input type="hidden" name={"#{@name}[all_reverse_sites]"} value="false" />
        <input
          type="checkbox"
          id={"#{@id_prefix}_all_reverse_sites"}
          name={"#{@name}[all_reverse_sites]"}
          value="true"
          checked={@form["all_reverse_sites"] == "true"}
          class="alternera-check"
        />
        <span class="text-sm text-gray-700 dark:text-gray-300">All reverse sites</span>
      </label>
      <input type="hidden" name={"#{@name}[reverse_site_ids][]"} value="" />
      <div
        id={"#{@id_prefix}_reverse_site_list"}
        class={["mt-2 ml-6 space-y-2", @form["all_reverse_sites"] == "true" && "hidden"]}
      >
        <p
          :if={@reverse_sites == []}
          id={"#{@id_prefix}_no_reverse_sites"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          This tenant has no reverse sites yet.
        </p>
        <label :for={site <- @reverse_sites} class="flex items-center gap-2">
          <input
            type="checkbox"
            id={"#{@id_prefix}_reverse_site_#{site.id}"}
            name={"#{@name}[reverse_site_ids][]"}
            value={site.id}
            checked={site.id in @selected_ids}
            class="alternera-check"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">{site.name}</span>
        </label>
      </div>
    </div>
    """
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true
  attr :usage_plans, :list, required: true

  # The usage plan of the create and edit modals; `usage_plan_change/2` reads it.
  defp usage_plan_field(assigns) do
    ~H"""
    <div id={"#{@id_prefix}_usage_plan_field"}>
      <.alternera_select
        id={"#{@id_prefix}_usage_plan"}
        label="Usage plan"
        name={"#{@name}[usage_plan_id]"}
        value={@form["usage_plan_id"]}
        options={UsagePlansTab.plan_options(@usage_plans)}
        prompt="No plan"
        help="How much this client may send, at the forward door and at each reverse site, counted apart per site. No plan: a reverse site's plan for signed-in clients applies there. Plans are made in the Usage plans section of the Reverse Sites tab."
      />
    </div>
    """
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true
  attr :environments, :list, required: true

  # The environment of the create and edit modals: Saved, and with the
  # licence every environment. `EnvironmentTag.change/1` reads it.
  defp environment_field(assigns) do
    ~H"""
    <div id={"#{@id_prefix}_environment_field"}>
      <.alternera_select
        id={"#{@id_prefix}_environment"}
        label="Environment"
        name={"#{@name}[environment_id]"}
        value={@form["environment_id"]}
        options={EnvironmentTag.select_options(@environments, @form["environment_id"])}
        prompt="None"
        help="The environment this client's requests run in, at the forward door and at every reverse site. It wins over a reverse site's environment. Saved runs the pipelines as saved, before a release makes them live. None: the site's, or what is live."
      />
    </div>
    """
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true
  attr :lapsed, :boolean, default: false

  # The relay opt-in of the create and edit modals, in the same form as the
  # test-control one above and with the same hidden "false" partner. The call
  # sites render it only while `relay_client_address_offered?/2` holds;
  # `lapsed` adds the note for a box that is shown because the client still
  # holds the flag although licensing no longer covers the relay.
  defp relay_client_address_field(assigns) do
    ~H"""
    <div id={"#{@id_prefix}_relay_client_address_field"}>
      <div class="flex items-center gap-2">
        <input type="hidden" name={"#{@name}[relay_client_address]"} value="false" />
        <input
          type="checkbox"
          id={"#{@id_prefix}_relay_client_address"}
          name={"#{@name}[relay_client_address]"}
          value="true"
          checked={@form["relay_client_address"] == "true"}
          class="alternera-check"
        />
        <label
          for={"#{@id_prefix}_relay_client_address"}
          class="text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          Relay client address
        </label>
      </div>
      <p
        id={"#{@id_prefix}_relay_client_address_hint"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300"
      >
        {relay_client_address_hint()}
      </p>
      <p
        :if={@lapsed}
        id={"#{@id_prefix}_relay_client_address_lapsed"}
        class="mt-1 text-xs text-amber-700 dark:text-amber-300"
      >
        Licensing no longer covers the companion relay. The box can be switched off here; it
        cannot be switched on again unless licensing covers the relay.
      </p>
    </div>
    """
  end

  defp relay_client_address_hint do
    "Lets a connection that authenticates as this client over the companion relay's channel " <>
      "say which client it is carrying; that address is then recorded as the client's. " <>
      "Without it the address the proxy sees is recorded. Switch it on for the client the " <>
      "relay itself connects as."
  end

  # Read when the tab mounts and again each time a modal opens, so a modal
  # agrees with the licence of the moment it was opened.
  defp assign_secure_relay_licensed(socket) do
    assign(
      socket,
      :secure_relay_licensed?,
      Alternera.Licensing.feature_enabled?(:secure_relay)
    )
  end

  # The full selectors need the licence AND something to select. The licence is
  # read once per update into `@compiled_versions_licensed?` so every row of a
  # render agrees with `lapsed_version_pins/2`.
  defp has_any_versions?(false, _available_versions), do: false

  defp has_any_versions?(true, available_versions) when is_map(available_versions),
    do: Enum.any?(available_versions, fn {_type, versions} -> versions != [] end)

  defp has_any_versions?(true, _available_versions), do: false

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

  defp open_editor(socket, client_id) do
    key = ClientItem.key(socket.assigns.tenant.id, client_id)
    Workbench.open_or_queue(socket, key, tenant: :key)
  end
end
