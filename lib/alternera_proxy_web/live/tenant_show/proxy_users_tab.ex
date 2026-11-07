defmodule AlterneraProxyWeb.TenantShow.ProxyUsersTab do
  @moduledoc """
  LiveComponent for managing proxy users in tenant settings.
  Loads data asynchronously to avoid blocking the UI.
  """

  use AlterneraProxyWeb, :live_component

  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.{
    ProxyIpAddress,
    ProxyUser,
    ProxyUserApiKey,
    ProxyUserJwtSubject,
    TenantRole,
    TrustedIssuer
  }

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines.CompilationStatus
  alias AlterneraProxy.Pipelines.Runtime, as: PipelinesRuntime
  alias AlterneraProxy.Policies.SuperAdminCheck
  alias AlterneraProxy.Proxy.{Authenticator, ReverseSite}
  alias AlterneraProxy.SSL.ProxyClientCertificate
  alias AlterneraProxy.Testing.{TestsRuntime, TestsStorage}
  alias AlterneraProxyWeb.Live.Shared.{CompiledVersions, Pagination}
  alias AlterneraProxyWeb.TenantShow.UsagePlansTab

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_proxy_users, [])
      |> Pagination.assign_page(:proxy_users, [], 1)
      |> assign(:loading, true)
      |> assign(:new_proxy_user, nil)
      |> assign(:show_proxy_password, false)
      |> assign(:show_create_proxy_user_modal, false)
      |> assign(:create_proxy_user_form, default_create_proxy_user_form())
      |> assign(:create_proxy_user_error, nil)
      |> assign(:editing_proxy_user, nil)
      |> assign(:edit_proxy_user_form, %{})
      |> assign(:edit_proxy_user_error, nil)
      |> assign(:editing_cert_count, 0)
      |> assign(:assignable_certificates, [])
      |> assign(
        :secure_ingress_licensed?,
        AlterneraProxy.Licensing.feature_enabled?(:secure_ingress)
      )
      |> assign(:managing_ip_user, nil)
      |> assign(:managing_ip_addresses, [])
      |> assign(:can_claim_ip, false)
      |> assign(:ip_error, nil)
      |> assign(:managing_keys_user, nil)
      |> assign(:managing_api_keys, [])
      |> assign(:new_api_key, nil)
      |> assign(:api_key_error, nil)
      |> assign(:api_key_form, default_api_key_form())
      |> assign(:managing_jwt_subjects, [])
      |> assign(:trusted_issuers, [])
      |> assign(:jwt_subject_form, default_jwt_subject_form())
      |> assign(:jwt_subject_error, nil)
      |> assign(:reverse_sites, [])
      |> assign(:usage_plans, [])
      |> assign(:available_versions, %{})
      |> assign(:active_versions, %{})
      |> assign(:pipeline_available_versions, [])
      |> assign(:pipeline_active_version, nil)
      |> assign_compiled_versions_licensed()
      |> assign_secure_relay_licensed()
      |> assign_client_auth_licensed()
      |> assign(:can_grant_pipelines?, false)

    {:ok, socket}
  end

  @impl true
  # Access certificates are managed in a sibling section of this same tab, so
  # the per-row cert-count indicator and no-cert warnings have to be refreshed
  # when a registration is created, generated, deleted or (de)activated (the
  # tenant-scoped clause below only reloads on a tenant change). Reuses the
  # async Task loader, so the rows arrive via the __async_proxy_users__ clause.
  def update(%{reload_proxy_users: true}, socket) do
    {:ok, socket |> assign_compiled_versions_licensed() |> load_proxy_users_async()}
  end

  # Handle async data arriving from Task. The rows are held whole and sliced in
  # memory: a tenant has tens of proxy users, and every reload (create, delete,
  # version change) re-reads the list anyway. Staying on the current page keeps
  # an edit from throwing the operator back to page 1; `assign_page/4` clamps a
  # page that no longer exists.
  def update(%{__async_proxy_users__: proxy_users}, socket) do
    socket =
      socket
      |> assign(:all_proxy_users, proxy_users)
      |> Pagination.assign_page(:proxy_users, proxy_users, socket.assigns.proxy_users_page)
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

    # Load proxy users async if tenant changed or first load
    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> assign_can_grant_pipelines()
        |> assign(:loading, true)
        |> load_version_data(tenant.id)
        |> load_proxy_users_async()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("show_create_proxy_user_modal", _params, socket) do
    socket =
      socket
      |> assign_secure_relay_licensed()
      |> assign_client_auth_licensed()
      |> assign_can_grant_pipelines()
      |> assign_reverse_sites()
      |> assign_usage_plans()
      |> assign(:show_create_proxy_user_modal, true)
      |> assign(:create_proxy_user_form, default_create_proxy_user_form())
      |> assign(:create_proxy_user_error, nil)
      |> assign(
        :assignable_certificates,
        offerable_certificates(socket, nil)
      )

    {:noreply, socket}
  end

  def handle_event("hide_create_proxy_user_modal", _params, socket) do
    {:noreply, assign(socket, :show_create_proxy_user_modal, false)}
  end

  def handle_event(
        "update_create_proxy_user_form",
        %{"create_proxy_user_form" => form_params},
        socket
      ) do
    socket = assign(socket, :create_proxy_user_form, form_params)
    {:noreply, socket}
  end

  def handle_event(
        "create_proxy_user",
        %{"create_proxy_user_form" => %{"display_name" => display_name} = form_params},
        socket
      ) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    auth_methods = parse_auth_methods(form_params)
    auth_match = parse_auth_match(form_params["auth_match"])

    if auth_methods == [] do
      socket =
        socket
        |> assign(:create_proxy_user_form, form_params)
        |> assign(:create_proxy_user_error, "Select at least one authentication method")

      {:noreply, socket}
    else
      case ProxyUser.create(
             Map.merge(
               %{
                 tenant_id: tenant.id,
                 display_name: display_name,
                 auth_methods: auth_methods,
                 auth_match: auth_match,
                 test_control_headers: parse_test_control_headers(form_params),
                 active: true
               },
               relay_client_address_change(form_params)
               |> Map.merge(pipelines_grant_change(form_params, socket))
               |> Map.merge(groups_change(form_params))
               |> Map.merge(token_scopes_change(form_params))
               |> Map.merge(allowed_networks_change(form_params))
               |> Map.merge(reverse_sites_change(form_params))
               |> Map.merge(usage_plan_change(form_params, socket.assigns.usage_plans))
             ),
             actor: current_user,
             tenant: tenant.id
           ) do
        {:ok, proxy_user} ->
          # Bind the certificates picked in the modal. This is the whole point
          # of the cert-first flow: the user is created already able to
          # authenticate, instead of being useless until someone remembers to
          # go back and attach a certificate.
          if :client_cert in auth_methods do
            apply_certificate_selection(
              socket.assigns.assignable_certificates,
              selected_cert_ids(form_params),
              proxy_user.id,
              tenant.id,
              current_user
            )
          end

          new_proxy_user = %{
            id: proxy_user.id,
            username: proxy_user.username,
            password: proxy_user.__metadata__[:plaintext_password],
            display_name: proxy_user.display_name,
            auth_methods: proxy_user.auth_methods,
            auth_match: proxy_user.auth_match,
            message: credentials_message(proxy_user.auth_methods, :created)
          }

          socket =
            socket
            |> assign(:show_create_proxy_user_modal, false)
            |> assign(:new_proxy_user, new_proxy_user)
            |> assign(:show_proxy_password, false)
            |> load_proxy_users_async()

          notify_parent({:success, "Proxy user created successfully"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to create proxy user: #{inspect(error)}")

          socket =
            socket
            |> assign(:create_proxy_user_form, form_params)
            |> assign(:create_proxy_user_error, format_changeset_errors(error))

          {:noreply, socket}
      end
    end
  end

  def handle_event("show_edit_proxy_user_modal", %{"id" => proxy_user_id}, socket) do
    tenant_id = socket.assigns.tenant.id
    current_user = socket.assigns.current_user

    case get_proxy_user(proxy_user_id, tenant_id, current_user) do
      {:ok, proxy_user} ->
        form = %{
          "display_name" => proxy_user.display_name,
          "method_password" => to_string(:password in proxy_user.auth_methods),
          "method_ip" => to_string(:ip in proxy_user.auth_methods),
          "method_api_key" => to_string(:api_key in proxy_user.auth_methods),
          "method_jwt" => to_string(:jwt in proxy_user.auth_methods),
          "method_client_cert" => to_string(:client_cert in proxy_user.auth_methods),
          "auth_match" => Atom.to_string(proxy_user.auth_match),
          "test_control_headers" => to_string(proxy_user.test_control_headers == true),
          "pipelines_may_act_as" => to_string(proxy_user.pipelines_may_act_as == true),
          "relay_client_address" => to_string(proxy_user.relay_client_address == true),
          "groups" => Enum.join(proxy_user.groups || [], ", "),
          "token_scopes" => Enum.join(proxy_user.token_scopes || [], " "),
          "allowed_networks" => Enum.join(proxy_user.allowed_networks || [], ", "),
          "all_reverse_sites" => to_string(proxy_user.all_reverse_sites == true),
          "reverse_site_ids" => proxy_user.reverse_site_ids || [],
          "usage_plan_id" => proxy_user.usage_plan_id || ""
        }

        assignable = offerable_certificates(socket, proxy_user.id)

        socket =
          socket
          |> assign_secure_relay_licensed()
          |> assign_client_auth_licensed()
          |> assign_can_grant_pipelines()
          |> assign_reverse_sites()
          |> assign_usage_plans()
          |> assign(:editing_proxy_user, proxy_user)
          # Certificates already bound to this user start checked, so saving
          # without touching them is a no-op rather than a mass unbind.
          |> assign(
            :edit_proxy_user_form,
            Map.put(
              form,
              "cert_ids",
              assignable |> Enum.filter(& &1.assigned?) |> Enum.map(& &1.id)
            )
          )
          |> assign(:edit_proxy_user_error, nil)
          |> assign(:assignable_certificates, assignable)
          |> assign(
            :editing_cert_count,
            count_client_certificates(proxy_user.id, tenant_id, current_user)
          )

        {:noreply, socket}

      {:error, :not_found} ->
        Logger.warning(
          "Proxy user #{proxy_user_id} not found for tenant #{tenant_id} — cannot open the edit modal"
        )

        notify_parent({:error, "That proxy user no longer exists"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to load proxy user #{proxy_user_id} for editing: #{inspect(error)}")

        notify_parent({:error, "Could not open the proxy user for editing"})
        {:noreply, socket}
    end
  end

  def handle_event("hide_edit_proxy_user_modal", _params, socket) do
    socket =
      socket
      |> assign(:editing_proxy_user, nil)
      |> assign(:edit_proxy_user_form, %{})
      |> assign(:edit_proxy_user_error, nil)

    {:noreply, socket}
  end

  def handle_event(
        "update_edit_proxy_user_form",
        %{"edit_proxy_user_form" => form_params},
        socket
      ) do
    {:noreply,
     assign(
       socket,
       :edit_proxy_user_form,
       keep_cert_ids(form_params, socket.assigns.edit_proxy_user_form)
     )}
  end

  def handle_event(
        "update_proxy_user_auth",
        %{"edit_proxy_user_form" => %{"display_name" => display_name} = form_params},
        socket
      ) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    proxy_user = socket.assigns.editing_proxy_user
    auth_methods = parse_auth_methods(form_params)
    auth_match = parse_auth_match(form_params["auth_match"])

    cond do
      is_nil(proxy_user) ->
        {:noreply, socket}

      auth_methods == [] ->
        socket =
          socket
          |> assign(:edit_proxy_user_form, form_params)
          |> assign(:edit_proxy_user_error, "Select at least one authentication method")

        {:noreply, socket}

      true ->
        case ProxyUser.update(
               proxy_user,
               Map.merge(
                 %{
                   display_name: display_name,
                   auth_methods: auth_methods,
                   auth_match: auth_match,
                   test_control_headers: parse_test_control_headers(form_params)
                 },
                 relay_client_address_change(form_params)
                 |> Map.merge(pipelines_grant_change(form_params, socket))
                 |> Map.merge(groups_change(form_params))
                 |> Map.merge(token_scopes_change(form_params))
                 |> Map.merge(allowed_networks_change(form_params))
                 |> Map.merge(reverse_sites_change(form_params))
                 |> Map.merge(usage_plan_change(form_params, socket.assigns.usage_plans))
               ),
               actor: current_user,
               tenant: tenant.id
             ) do
          {:ok, updated} ->
            # Bind/release the certificates ticked in the modal. Dropping
            # :client_cert releases them all — leaving a certificate pointing
            # at a user who can no longer present one is just confusing.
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
                  |> assign(:new_proxy_user, %{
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
              |> assign(:editing_proxy_user, nil)
              |> assign(:edit_proxy_user_form, %{})
              |> assign(:edit_proxy_user_error, nil)
              |> load_proxy_users_async()

            notify_parent({:success, "Proxy user updated successfully"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to update proxy user #{proxy_user.id}: #{inspect(error)}")

            socket =
              socket
              |> assign(:edit_proxy_user_form, form_params)
              |> assign(:edit_proxy_user_error, format_changeset_errors(error))

            {:noreply, socket}
        end
    end
  end

  def handle_event("proxy_users_page", %{"page" => page}, socket) do
    socket =
      Pagination.assign_page(
        socket,
        :proxy_users,
        socket.assigns.all_proxy_users,
        Pagination.parse_page(page)
      )

    {:noreply, socket}
  end

  def handle_event("close_new_proxy_user", _params, socket) do
    {:noreply, assign(socket, :new_proxy_user, nil)}
  end

  def handle_event("toggle_proxy_password", _params, socket) do
    {:noreply, assign(socket, :show_proxy_password, !socket.assigns.show_proxy_password)}
  end

  def handle_event("toggle_proxy_user", %{"id" => proxy_user_id}, socket) do
    current_user = socket.assigns.current_user

    case get_proxy_user(proxy_user_id, socket.assigns.tenant.id, socket.assigns.current_user) do
      {:ok, proxy_user} ->
        new_status = !proxy_user.active

        case ProxyUser.update(proxy_user, %{active: new_status},
               actor: current_user,
               tenant: socket.assigns.tenant.id
             ) do
          {:ok, _} ->
            status_text = if new_status, do: "enabled", else: "disabled"
            socket = load_proxy_users_async(socket)
            notify_parent({:success, "Proxy user #{status_text} successfully"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to toggle proxy user #{proxy_user_id}: #{inspect(error)}")
            notify_parent({:error, "Failed to update proxy user status"})
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("delete_proxy_user", %{"id" => proxy_user_id}, socket) do
    current_user = socket.assigns.current_user

    case get_proxy_user(proxy_user_id, socket.assigns.tenant.id, socket.assigns.current_user) do
      {:ok, proxy_user} ->
        case ProxyUser.destroy(proxy_user, actor: current_user, tenant: socket.assigns.tenant.id) do
          :ok ->
            socket = load_proxy_users_async(socket)
            notify_parent({:success, "Proxy user deleted successfully"})
            {:noreply, socket}

          {:error, %Ash.Error.Invalid{errors: errors}} ->
            error_msg =
              case errors do
                [%{message: msg} | _] when is_binary(msg) -> msg
                _ -> "Cannot delete this proxy user. Please disable it instead."
              end

            notify_parent({:error, error_msg})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to delete proxy user #{proxy_user_id}: #{inspect(error)}")

            notify_parent(
              {:warning,
               "Cannot delete this proxy user. Please disable it instead to preserve audit trail."}
            )

            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("regenerate_proxy_password", %{"id" => proxy_user_id}, socket) do
    current_user = socket.assigns.current_user

    case get_proxy_user(proxy_user_id, socket.assigns.tenant.id, socket.assigns.current_user) do
      {:ok, %{auth_methods: auth_methods} = proxy_user} when is_list(auth_methods) ->
        if :password in auth_methods do
          regenerate_proxy_password(socket, proxy_user, proxy_user_id, current_user)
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

    # Only PINNING a version is licensed — clearing the pin (version nil =
    # tenant default) reverts to the free-tier default and must stay possible
    # after a license lapse.
    if not is_nil(version) and
         not AlterneraProxy.Licensing.feature_enabled?(:compiled_proxy_users) do
      Logger.warning(
        "[ProxyUsersTab] update_user_version blocked: :compiled_proxy_users feature not licensed (user_id=#{user_id}, type=#{type})"
      )

      notify_parent({:error, "Compiled proxy user versions are not available"})
      {:noreply, socket}
    else
      tenant_id = socket.assigns.tenant.id
      current_user = socket.assigns.current_user
      attr_key = version_type_to_attr(type)

      case get_proxy_user(user_id, tenant_id, current_user) do
        {:ok, proxy_user} ->
          apply_user_version_update(
            socket,
            proxy_user,
            attr_key,
            version,
            type,
            tenant_id,
            current_user
          )

        _ ->
          {:noreply, socket}
      end
    end
  end

  def handle_event("manage_ip_addresses", %{"id" => proxy_user_id}, socket) do
    case get_proxy_user(proxy_user_id, socket.assigns.tenant.id, socket.assigns.current_user) do
      {:ok, proxy_user} ->
        ip_addresses =
          load_proxy_user_ip_addresses(
            proxy_user.id,
            socket.assigns.tenant.id,
            socket.assigns.current_user
          )

        {:noreply,
         socket
         |> assign(:managing_ip_user, proxy_user)
         |> assign(:managing_ip_addresses, ip_addresses)
         |> assign(:can_claim_ip, can_claim_ip?(socket, proxy_user))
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
    proxy_user_id = params["proxy-user-id"]
    ip_address = params["ip"]
    description = params["description"]

    if String.trim(ip_address) == "" do
      {:noreply, assign(socket, :ip_error, "Please enter an IP address")}
    else
      case ProxyIpAddress.create(
             %{
               proxy_user_id: proxy_user_id,
               tenant_id: socket.assigns.tenant.id,
               ip_address: ip_address,
               description: if(String.trim(description) == "", do: nil, else: description),
               active: true
             },
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant.id
           ) do
        {:ok, _ip_address} ->
          ip_addresses =
            load_proxy_user_ip_addresses(
              proxy_user_id,
              socket.assigns.tenant.id,
              socket.assigns.current_user
            )

          socket = load_proxy_users_async(socket)

          notify_parent({:success, "IP address added successfully"})

          {:noreply,
           socket
           |> assign(:managing_ip_addresses, ip_addresses)
           |> assign(:ip_error, nil)}

        # The create policy refused the claim. It carries no field or
        # message, and the address may be perfectly valid, so this must not
        # fall through to the "already in use or is invalid" text below.
        # Leaving the inputs out of the modal stops nobody from pushing the
        # event, and the installation can gain a second tenant while the
        # modal is open.
        {:error, %Ash.Error.Forbidden{}} ->
          Logger.warning(
            "[ProxyUsersTab] add_ip_address refused for user " <>
              "#{inspect(socket.assigns.current_user.id)} in tenant " <>
              "#{inspect(socket.assigns.tenant.id)}: the user may not claim a source address"
          )

          {:noreply, assign(socket, :ip_error, ip_claim_refused_message())}

        {:error, %Ash.Error.Invalid{errors: errors}} ->
          error_msg =
            case errors do
              [%{message: msg} | _] when is_binary(msg) ->
                msg

              _ ->
                "This IP address is already in use or is invalid. Each IP can only be assigned once."
            end

          Logger.error("Failed to add IP address: #{inspect(errors)}")
          {:noreply, assign(socket, :ip_error, error_msg)}

        {:error, error} ->
          Logger.error("Failed to add IP address: #{inspect(error)}")

          {:noreply,
           assign(
             socket,
             :ip_error,
             "This IP address is already in use or is invalid. Each IP can only be assigned once."
           )}
      end
    end
  end

  def handle_event("toggle_ip_address", %{"id" => ip_id}, socket) do
    case find_and_toggle_ip_address(
           ip_id,
           socket.assigns.managing_ip_addresses,
           socket.assigns.current_user
         ) do
      {:ok, _} ->
        ip_addresses =
          load_proxy_user_ip_addresses(
            socket.assigns.managing_ip_user.id,
            socket.assigns.tenant.id,
            socket.assigns.current_user
          )

        socket = load_proxy_users_async(socket)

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
    case find_and_delete_ip_address(
           ip_id,
           socket.assigns.managing_ip_addresses,
           socket.assigns.current_user
         ) do
      {:ok, _} ->
        ip_addresses =
          load_proxy_user_ip_addresses(
            socket.assigns.managing_ip_user.id,
            socket.assigns.tenant.id,
            socket.assigns.current_user
          )

        socket = load_proxy_users_async(socket)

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

  # API keys of one proxy user, in a modal like the IP addresses above. The
  # list, turning a key off and deleting one never need the licence, so a
  # lapsed install can still revoke keys; creating one does, and the create
  # form is offered only while `@client_auth_licensed?` holds.
  def handle_event("manage_api_keys", %{"id" => proxy_user_id}, socket) do
    tenant_id = socket.assigns.tenant.id
    current_user = socket.assigns.current_user

    case get_proxy_user(proxy_user_id, tenant_id, current_user) do
      {:ok, proxy_user} ->
        {:noreply,
         socket
         |> assign_client_auth_licensed()
         |> assign(:managing_keys_user, proxy_user)
         |> assign(:managing_api_keys, load_api_keys(proxy_user.id, tenant_id, current_user))
         |> assign(:new_api_key, nil)
         |> assign(:api_key_error, nil)
         |> assign(:api_key_form, default_api_key_form())
         |> assign(
           :managing_jwt_subjects,
           load_jwt_subjects(proxy_user.id, tenant_id, current_user)
         )
         |> assign(:trusted_issuers, load_trusted_issuers(tenant_id, current_user))
         |> assign(:jwt_subject_form, default_jwt_subject_form())
         |> assign(:jwt_subject_error, nil)}

      {:error, error} ->
        Logger.warning(
          "Could not open the API keys of proxy user #{proxy_user_id} in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        notify_parent({:error, "Could not open the API keys of that proxy user"})
        {:noreply, socket}
    end
  end

  # Closing drops the plaintext of a key just created: it is shown once.
  def handle_event("close_api_keys", _params, socket) do
    {:noreply,
     socket
     |> assign(:managing_keys_user, nil)
     |> assign(:managing_api_keys, [])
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
    proxy_user = socket.assigns.managing_keys_user

    cond do
      is_nil(proxy_user) ->
        {:noreply, socket}

      not AlterneraProxy.Licensing.feature_enabled?(:client_auth) ->
        Logger.warning(
          "[ProxyUsersTab] create_api_key blocked: :client_auth feature not licensed " <>
            "(proxy_user_id=#{proxy_user.id})"
        )

        {:noreply,
         socket
         |> assign(:client_auth_licensed?, false)
         |> assign(:api_key_error, "Creating API keys is not covered by the current licence")}

      true ->
        create_api_key(socket, proxy_user, params)
    end
  end

  def handle_event("toggle_api_key", %{"id" => key_id}, socket) do
    with {:ok, key} <- find_api_key(socket, key_id),
         {:ok, _updated} <-
           ProxyUserApiKey.update(key, %{active: !key.active},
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
           ProxyUserApiKey.destroy(key,
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant.id
           ) do
      notify_parent({:success, "API key deleted"})

      socket =
        case socket.assigns.new_api_key do
          %{id: ^key_id} -> assign(socket, :new_api_key, nil)
          _ -> socket
        end

      {:noreply, socket |> reload_api_keys() |> load_proxy_users_async()}
    else
      {:error, error} ->
        Logger.error("Failed to delete API key #{key_id}: #{inspect(error)}")
        notify_parent({:error, "Failed to delete the API key"})
        {:noreply, socket}
    end
  end

  # Token subjects of the same proxy user, in the same modal: a JWT from a
  # trusted issuer whose subject claim is the subject signs in as this user.
  # Listing and removing one never need the licence; adding one does.
  def handle_event("update_jwt_subject_form", %{"jwt_subject" => params}, socket) do
    {:noreply, assign(socket, :jwt_subject_form, params)}
  end

  def handle_event("create_jwt_subject", %{"jwt_subject" => params}, socket) do
    proxy_user = socket.assigns.managing_keys_user

    cond do
      is_nil(proxy_user) ->
        {:noreply, socket}

      not AlterneraProxy.Licensing.feature_enabled?(:client_auth) ->
        Logger.warning(
          "[ProxyUsersTab] create_jwt_subject blocked: :client_auth feature not licensed " <>
            "(proxy_user_id=#{proxy_user.id})"
        )

        {:noreply,
         socket
         |> assign(:client_auth_licensed?, false)
         |> assign(
           :jwt_subject_error,
           "Adding token subjects is not covered by the current licence"
         )}

      true ->
        create_jwt_subject(socket, proxy_user, params)
    end
  end

  def handle_event("delete_jwt_subject", %{"id" => subject_id}, socket) do
    with {:ok, subject} <- find_jwt_subject(socket, subject_id),
         :ok <-
           ProxyUserJwtSubject.destroy(subject,
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant.id
           ) do
      notify_parent({:success, "Token subject removed"})
      {:noreply, socket |> reload_jwt_subjects() |> load_proxy_users_async()}
    else
      {:error, error} ->
        Logger.error("Failed to remove token subject #{subject_id}: #{inspect(error)}")
        notify_parent({:error, "Failed to remove the token subject"})
        {:noreply, socket}
    end
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:proxy_users_tab_notify, msg})
  end

  # Whether the modal offers the Add IP inputs. Creating a ProxyIpAddress
  # claims the address for the whole installation, and who may do that is the
  # resource's create policy, so the policy is asked rather than restated
  # here: the licensed super admin always, a tenant admin only while the
  # installation has a single tenant. Asked once when the modal opens (the
  # single-tenant check counts tenants), never per render. This decides what
  # is offered; the insert in "add_ip_address" is still what is authorized.
  defp can_claim_ip?(socket, proxy_user) do
    %{current_user: user, tenant: tenant} = socket.assigns

    case ProxyIpAddress.can_create(
           user,
           %{proxy_user_id: proxy_user.id, tenant_id: tenant.id},
           tenant: tenant.id
         ) do
      {:ok, false} ->
        false

      # `true`, or `:maybe` for a check only the insert can settle: offer the
      # inputs and let the insert answer.
      {:ok, _} ->
        true

      {:error, error} ->
        Logger.error(
          "[ProxyUsersTab] could not check whether user #{inspect(user.id)} may add an IP " <>
            "address in tenant #{inspect(tenant.id)}: #{inspect(error)}"
        )

        false
    end
  end

  # Shown where the Add IP inputs would be, and as the answer to a refused
  # "add_ip_address".
  defp ip_claim_refused_message,
    do: "Only a super admin can add an IP address on an installation with more than one tenant."

  defp regenerate_proxy_password(socket, proxy_user, proxy_user_id, current_user) do
    case ProxyUser.regenerate(proxy_user, actor: current_user) do
      {:ok, updated_proxy_user} ->
        # Reveal through the SAME assign the template renders (and that
        # "close_new_proxy_user" clears) — a regenerate that only toasted
        # "success" invalidated the old password while showing nobody the
        # new one, and left the plaintext sitting in an unrendered assign
        # for the life of the LiveView.
        socket =
          socket
          |> assign(:new_proxy_user, %{
            id: updated_proxy_user.id,
            username: updated_proxy_user.username,
            password: updated_proxy_user.__metadata__[:plaintext_password],
            display_name: updated_proxy_user.display_name,
            auth_methods: updated_proxy_user.auth_methods,
            auth_match: updated_proxy_user.auth_match,
            message: credentials_message(updated_proxy_user.auth_methods, :regenerated)
          })
          |> assign(:show_proxy_password, false)
          |> load_proxy_users_async()

        notify_parent({:success, "Password regenerated successfully"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error(
          "Failed to regenerate password for proxy user #{proxy_user_id}: #{inspect(error)}"
        )

        notify_parent({:error, "Failed to regenerate password"})
        {:noreply, socket}
    end
  end

  defp default_create_proxy_user_form do
    %{
      "display_name" => "",
      "method_password" => "true",
      "method_api_key" => "false",
      "method_jwt" => "false",
      "method_ip" => "false",
      "method_client_cert" => "false",
      "auth_match" => "any",
      "test_control_headers" => "false",
      "pipelines_may_act_as" => "false",
      "relay_client_address" => "false",
      "groups" => "",
      "token_scopes" => "",
      "allowed_networks" => "",
      "all_reverse_sites" => "false",
      "reverse_site_ids" => [],
      "usage_plan_id" => ""
    }
  end

  # The rows of the method list: form key, method, label, where it signs in.
  @method_rows [
    {"method_password", :password, "Password", "Forward proxy port"},
    {"method_api_key", :api_key, "API key",
     "Reverse sites and the token endpoint; keys are on the user's row"},
    {"method_jwt", :jwt, "Token from a trusted issuer",
     "Reverse sites, for the user's issuer subjects"},
    {"method_client_cert", :client_cert, "Client certificate",
     "Forward proxy port and reverse sites"},
    {"method_ip", :ip, "IP address",
     "Forward proxy port, and reverse sites that accept Client address. Single " <>
       "addresses, each reserved by one user, under Manage IP addresses"}
  ]

  # HTML checkboxes don't submit when unchecked — each checkbox is paired with
  # a hidden "false" input, so every method key is always present as
  # "true"/"false". Filtering on == "true" is robust to missing keys too.
  defp parse_auth_methods(form_params) do
    for {key, method, _label, _where} <- @method_rows, form_params[key] == "true", do: method
  end

  # The box has the same hidden "false" partner as the method checkboxes, so
  # unticking it on edit submits "false" and switches the flag off. A submit
  # without the key at all reads as off too: the flag lets a proxy user rewrite
  # the tenant's tests, so nothing but an explicit "true" turns it on.
  defp parse_test_control_headers(form_params), do: form_params["test_control_headers"] == "true"

  # What a submit changes about `relay_client_address`, as a map to merge into
  # the action's input. The box has the hidden "false" partner too, so an
  # unticked box submits "false" and switches the flag off. A submit without
  # the key leaves the flag alone: the box is not rendered when licensing does
  # not cover the companion relay, and an edit of another field must not
  # clear a flag the modal never showed. For the same reason "true" only
  # switches the flag on while the relay is covered; a lapsed box that is left
  # ticked keeps the stored value, it cannot be the way to set one.
  defp relay_client_address_change(form_params) do
    case form_params["relay_client_address"] do
      "false" ->
        %{relay_client_address: false}

      "true" ->
        if AlterneraProxy.Licensing.feature_enabled?(:secure_relay),
          do: %{relay_client_address: true},
          else: %{}

      _ ->
        %{}
    end
  end

  # What a submit changes about `groups`. The field is rendered only while
  # licensing covers `:client_auth`, so a submit without the key comes from a
  # modal that never showed it and leaves the stored groups alone: a lapsed
  # install never fails a save because of groups set while it was licensed.
  # The licence is read again here, so a modal opened before the licence
  # lapsed cannot write either; the resource policy refuses that regardless.
  defp groups_change(form_params) do
    case form_params["groups"] do
      text when is_binary(text) ->
        if AlterneraProxy.Licensing.feature_enabled?(:client_auth),
          do: %{groups: parse_groups(text)},
          else: %{}

      _ ->
        %{}
    end
  end

  # What a submit changes about `token_scopes`, gated as `groups_change/1`.
  # Space- or comma-separated, the first of each kept; the resource refuses a
  # scope in another form.
  defp token_scopes_change(form_params) do
    case form_params["token_scopes"] do
      text when is_binary(text) ->
        if AlterneraProxy.Licensing.feature_enabled?(:client_auth),
          do: %{token_scopes: text |> String.split([" ", ","], trim: true) |> Enum.uniq()},
          else: %{}

      _ ->
        %{}
    end
  end

  # What a submit changes about `allowed_networks`, gated as `groups_change/1`.
  # Space-, comma- or newline-separated; the resource checks each entry and
  # stores it in canonical form.
  defp allowed_networks_change(form_params) do
    case form_params["allowed_networks"] do
      text when is_binary(text) ->
        if AlterneraProxy.Licensing.feature_enabled?(:client_auth),
          do: %{allowed_networks: String.split(text, [" ", ",", "\n", "\r"], trim: true)},
          else: %{}

      _ ->
        %{}
    end
  end

  # What a submit changes about where the user's API keys sign in. Like
  # Groups: the fields are rendered only while licensing covers
  # `:client_auth`, a submit without the keys leaves the stored values alone,
  # and the licence is read again here. The site list carries a hidden ""
  # partner so that unticking every site still submits an (empty) list, and
  # it stays in the form (hidden) while "All reverse sites" is ticked, so
  # ticking that box does not forget the sites picked before.
  defp reverse_sites_change(form_params) do
    if AlterneraProxy.Licensing.feature_enabled?(:client_auth) do
      all_change =
        case form_params["all_reverse_sites"] do
          "true" -> %{all_reverse_sites: true}
          "false" -> %{all_reverse_sites: false}
          _ -> %{}
        end

      ids_change =
        case form_params["reverse_site_ids"] do
          ids when is_list(ids) ->
            %{reverse_site_ids: ids |> Enum.reject(&(&1 == "")) |> Enum.uniq()}

          _ ->
            %{}
        end

      Map.merge(all_change, ids_change)
    else
      %{}
    end
  end

  # What a submit changes about the user's usage plan, gated as
  # `groups_change/1`: the select is rendered only while licensing covers
  # `:client_auth`, a submit without the key leaves the stored plan alone,
  # and the licence is read again here. "" (No plan) clears it; a plan the
  # modal did not list (deleted since) is none too.
  defp usage_plan_change(form_params, plans) do
    case form_params["usage_plan_id"] do
      id when is_binary(id) ->
        if AlterneraProxy.Licensing.feature_enabled?(:client_auth),
          do: %{usage_plan_id: UsagePlansTab.known_plan_id(id, plans)},
          else: %{}

      _ ->
        %{}
    end
  end

  # The tenant's usage plans, offered by the Usage plan field. Read when a
  # modal opens, and only while the field is shown, so a plan made in the
  # Usage plans section shows at the next open.
  defp assign_usage_plans(socket) do
    if socket.assigns.client_auth_licensed? do
      assign(
        socket,
        :usage_plans,
        UsagePlansTab.load_plans(socket.assigns.tenant.id, socket.assigns.current_user)
      )
    else
      assign(socket, :usage_plans, [])
    end
  end

  # A proxy user with no forward sign-in method signs in only at reverse
  # sites, with an API key, which is the licensed client auth. Without that
  # licence such a user could do nothing at all, so the modals keep asking
  # for a method.

  # The tenant's reverse sites, offered by the Reverse sites field. Read when
  # a modal opens, and only while the field is shown.
  defp assign_reverse_sites(socket) do
    if socket.assigns.client_auth_licensed? do
      assign(socket, :reverse_sites, load_reverse_sites(socket))
    else
      assign(socket, :reverse_sites, [])
    end
  end

  defp load_reverse_sites(socket) do
    tenant_id = socket.assigns.tenant.id

    ReverseSite
    |> Ash.Query.select([:id, :name])
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: socket.assigns.current_user, tenant: tenant_id)
    |> case do
      {:ok, sites} ->
        Enum.map(sites, &%{id: &1.id, name: &1.name})

      {:error, error} ->
        Logger.error("Failed to load reverse sites for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  defp selected_reverse_site_ids(form) do
    case form["reverse_site_ids"] do
      ids when is_list(ids) -> ids
      id when is_binary(id) -> [id]
      _ -> []
    end
  end

  defp default_api_key_form, do: %{"name" => "", "expires_on" => ""}

  defp default_jwt_subject_form, do: %{"trusted_issuer_id" => "", "subject" => ""}

  defp create_jwt_subject(socket, proxy_user, params) do
    tenant_id = socket.assigns.tenant.id
    subject = String.trim(params["subject"] || "")
    issuer_id = params["trusted_issuer_id"] || ""

    cond do
      not Enum.any?(socket.assigns.trusted_issuers, &(&1.id == issuer_id)) ->
        Logger.warning(
          "[ProxyUsersTab] token subject for proxy user #{proxy_user.id} refused: " <>
            "no trusted issuer #{inspect(issuer_id)} in the list"
        )

        {:noreply,
         socket
         |> assign(:jwt_subject_form, params)
         |> assign(:jwt_subject_error, "Pick a trusted issuer")}

      subject == "" ->
        Logger.warning(
          "[ProxyUsersTab] token subject for proxy user #{proxy_user.id} refused: blank subject"
        )

        {:noreply,
         socket
         |> assign(:jwt_subject_form, params)
         |> assign(:jwt_subject_error, "The subject cannot be blank")}

      true ->
        case ProxyUserJwtSubject.create(
               %{
                 proxy_user_id: proxy_user.id,
                 trusted_issuer_id: issuer_id,
                 tenant_id: tenant_id,
                 subject: subject
               },
               actor: socket.assigns.current_user,
               tenant: tenant_id
             ) do
          {:ok, _subject} ->
            notify_parent({:success, "Token subject added"})

            {:noreply,
             socket
             |> assign(:jwt_subject_error, nil)
             |> assign(:jwt_subject_form, %{
               default_jwt_subject_form()
               | "trusted_issuer_id" => issuer_id
             })
             |> reload_jwt_subjects()
             |> load_proxy_users_async()}

          {:error, error} ->
            Logger.error(
              "Failed to add a token subject for proxy user #{proxy_user.id}: #{inspect(error)}"
            )

            {:noreply,
             socket
             |> assign(:jwt_subject_form, params)
             |> assign(:jwt_subject_error, format_changeset_errors(error))}
        end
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
          load_jwt_subjects(user.id, socket.assigns.tenant.id, socket.assigns.current_user)
        )
    end
  end

  defp load_jwt_subjects(proxy_user_id, tenant_id, current_user) do
    ProxyUserJwtSubject
    |> Ash.Query.filter(proxy_user_id == ^proxy_user_id)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.Query.load(:trusted_issuer)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, subjects} ->
        subjects

      {:error, error} ->
        Logger.error(
          "Failed to load the token subjects of proxy user #{proxy_user_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp load_trusted_issuers(tenant_id, current_user) do
    TrustedIssuer
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, issuers} ->
        issuers

      {:error, error} ->
        Logger.error(
          "Failed to load the trusted issuers of tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  # Only a subject in the open modal's list can be removed, so a crafted id
  # of another user's subject does nothing.
  defp find_jwt_subject(socket, subject_id) do
    case Enum.find(socket.assigns.managing_jwt_subjects, &(&1.id == subject_id)) do
      nil -> {:error, :not_found}
      subject -> {:ok, subject}
    end
  end

  # How many token subjects each proxy user of the tenant has, for the row's
  # summary and whether its sign-in button shows after a licence lapse.
  defp jwt_subject_counts(tenant_id, current_user) do
    ProxyUserJwtSubject
    |> Ash.Query.select([:id, :proxy_user_id])
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, subjects} ->
        Enum.frequencies_by(subjects, & &1.proxy_user_id)

      {:error, error} ->
        Logger.error(
          "Failed to count the token subjects of tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  defp create_api_key(socket, proxy_user, params) do
    tenant_id = socket.assigns.tenant.id
    name = String.trim(params["name"] || "")

    case parse_expiry(params["expires_on"]) do
      {:error, message} ->
        Logger.warning(
          "[ProxyUsersTab] API key for proxy user #{proxy_user.id} refused: #{message}"
        )

        {:noreply, socket |> assign(:api_key_form, params) |> assign(:api_key_error, message)}

      {:ok, expires_at} ->
        case ProxyUserApiKey.create(
               %{
                 proxy_user_id: proxy_user.id,
                 tenant_id: tenant_id,
                 name: name,
                 expires_at: expires_at
               },
               actor: socket.assigns.current_user,
               tenant: tenant_id
             ) do
          {:ok, key} ->
            notify_parent({:success, "API key created"})

            {:noreply,
             socket
             |> assign(:new_api_key, %{
               id: key.id,
               name: key.name,
               key: key.__metadata__[:plaintext_key]
             })
             |> assign(:api_key_error, nil)
             |> assign(:api_key_form, default_api_key_form())
             |> reload_api_keys()
             |> load_proxy_users_async()}

          {:error, error} ->
            Logger.error(
              "Failed to create an API key for proxy user #{proxy_user.id}: #{inspect(error)}"
            )

            {:noreply,
             socket
             |> assign(:api_key_form, params)
             |> assign(:api_key_error, format_changeset_errors(error))}
        end
    end
  end

  # The form takes a date; the key stops signing in at the end of that day
  # (UTC). Blank: no expiry.
  defp parse_expiry(value) when value in [nil, ""], do: {:ok, nil}

  defp parse_expiry(value) when is_binary(value) do
    with {:ok, date} <- Date.from_iso8601(value),
         {:ok, expires_at} <- DateTime.new(date, ~T[23:59:59], "Etc/UTC") do
      if Date.compare(date, Date.utc_today()) == :lt,
        do: {:error, "The expiry date has already passed"},
        else: {:ok, expires_at}
    else
      _ -> {:error, "The expiry date is not a valid date"}
    end
  end

  defp parse_expiry(_), do: {:error, "The expiry date is not a valid date"}

  defp reload_api_keys(socket) do
    case socket.assigns.managing_keys_user do
      nil ->
        socket

      user ->
        assign(
          socket,
          :managing_api_keys,
          load_api_keys(user.id, socket.assigns.tenant.id, socket.assigns.current_user)
        )
    end
  end

  defp load_api_keys(proxy_user_id, tenant_id, current_user) do
    ProxyUserApiKey
    |> Ash.Query.filter(proxy_user_id == ^proxy_user_id)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, keys} ->
        keys

      {:error, error} ->
        Logger.error(
          "Failed to load the API keys of proxy user #{proxy_user_id}: #{inspect(error)}"
        )

        []
    end
  end

  # Only a key in the open modal's list can be changed, so a crafted id of
  # another user's key does nothing.
  defp find_api_key(socket, key_id) do
    case Enum.find(socket.assigns.managing_api_keys, &(&1.id == key_id)) do
      nil -> {:error, :not_found}
      key -> {:ok, key}
    end
  end

  defp api_key_expired?(%{expires_at: nil}), do: false

  defp api_key_expired?(%{expires_at: expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) != :gt

  defp format_datetime(nil), do: "never"
  defp format_datetime(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
  defp format_datetime(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  # Whether the row offers the API keys button (keys and token subjects):
  # while the licence covers creating them, and after it lapsed for a user
  # that still has some, so they can be turned off or removed.
  defp api_keys_offered?(true, _user), do: true

  defp api_keys_offered?(false, user),
    do: (Map.get(user, :api_key_count) || 0) > 0 or (Map.get(user, :jwt_subject_count) || 0) > 0

  # "Ops, billing , ops,, " -> ["ops", "billing"]: split on commas, trim,
  # lower-case, drop blanks, keep the first of each name. Nothing else is
  # rewritten: a name in another form reaches the resource, whose constraint
  # refuses it with an error shown in the modal.
  defp parse_groups(text) do
    text
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  # What a submit changes about `pipelines_may_act_as`. Only a tenant admin
  # (or a super admin, whom the resource policy lets through as well) is shown
  # the box, and the box carries the hidden "false" partner, so a submit
  # without the key comes from a modal that never offered it and leaves the
  # grant alone. The resource policy refuses anyone else regardless.
  defp pipelines_grant_change(form_params, socket) do
    case {socket.assigns.can_grant_pipelines?, form_params["pipelines_may_act_as"]} do
      {true, "true"} -> %{pipelines_may_act_as: true}
      {true, "false"} -> %{pipelines_may_act_as: false}
      _ -> %{}
    end
  end

  # Whether the current user may change `pipelines_may_act_as`: the same rule
  # as the ProxyUser policy (a tenant admin of this tenant, or a super admin
  # while licensing covers the bypass). Read when the tenant is first set and
  # again each time a modal opens, so a role changed mid-session takes
  # the box away before the policy would refuse the save.
  defp assign_can_grant_pipelines(socket) do
    current_user = socket.assigns.current_user
    tenant = socket.assigns.tenant

    can_grant? =
      SuperAdminCheck.match?(current_user, %{}, []) or
        TenantRole.tenant_admin?(current_user, tenant.id)

    assign(socket, :can_grant_pipelines?, can_grant?)
  end

  defp parse_auth_match("all"), do: :all
  defp parse_auth_match(_), do: :any

  defp credentials_message(auth_methods, :created) do
    cond do
      :password in auth_methods ->
        "Proxy user created! Save these credentials - the password won't be shown again."

      :api_key in auth_methods ->
        "Proxy user created! Create an API key for it on its row to sign in at reverse sites."

      true ->
        "Proxy user created! Password authentication is not enabled for this user."
    end
  end

  defp credentials_message(_auth_methods, :password_enabled) do
    "Password authentication enabled! Save these credentials - the password won't be shown again."
  end

  defp credentials_message(_auth_methods, :regenerated) do
    "Password regenerated! Save these credentials - the password won't be shown again."
  end

  # Binding a certificate goes through the resource's :update action, which is
  # gated on the :secure_ingress licence — offering a picker that could only
  # fail would be worse than not offering one.
  defp offerable_certificates(socket, proxy_user_id) do
    if socket.assigns.secure_ingress_licensed? do
      assignable_certificates(
        socket.assigns.tenant.id,
        socket.assigns.current_user,
        proxy_user_id
      )
    else
      []
    end
  end

  @doc false
  # Certificates a proxy user may be given: every UNASSIGNED one, plus the
  # ones already bound to this user (nil when creating). A certificate binds
  # to exactly one user, so offering someone else's would mean silently
  # stealing it.
  defp assignable_certificates(tenant_id, current_user, proxy_user_id) do
    ProxyClientCertificate
    |> Ash.Query.new()
    |> assignable_filter(proxy_user_id)
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, certs} ->
        Enum.map(certs, fn cert ->
          %{id: cert.id, name: cert.name, assigned?: cert.proxy_user_id != nil}
        end)

      {:error, error} ->
        Logger.error("Failed to load assignable client certificates: #{inspect(error)}")
        []
    end
  end

  # Creating a user (no id yet): only unassigned certificates are on offer.
  defp assignable_filter(query, nil), do: Ash.Query.filter(query, is_nil(proxy_user_id))

  defp assignable_filter(query, proxy_user_id),
    do: Ash.Query.filter(query, is_nil(proxy_user_id) or proxy_user_id == ^proxy_user_id)

  # Bind the selected certificates to this user and release the ones that were
  # offered but left unchecked. Only certificates that were ON the form are
  # touched, so a concurrent assignment elsewhere is never silently undone.
  defp apply_certificate_selection(offered, selected_ids, proxy_user_id, tenant_id, current_user) do
    Enum.each(offered, fn cert ->
      desired = if cert.id in selected_ids, do: proxy_user_id, else: nil
      currently = if cert.assigned?, do: proxy_user_id, else: nil

      if desired != currently do
        bind_certificate(cert, desired, tenant_id, current_user)
      end
    end)
  end

  defp bind_certificate(cert, proxy_user_id, tenant_id, current_user) do
    with {:ok, record} <-
           Ash.get(ProxyClientCertificate, cert.id, actor: current_user, tenant: tenant_id),
         {:ok, _updated} <-
           ProxyClientCertificate.update(record, %{proxy_user_id: proxy_user_id},
             actor: current_user,
             tenant: tenant_id
           ) do
      :ok
    else
      {:error, error} ->
        Logger.error(
          "Failed to bind client certificate #{cert.id} to proxy user " <>
            "#{inspect(proxy_user_id)}: #{inspect(error)}"
        )

        :error
    end
  end

  defp selected_cert_ids(form_params) do
    case form_params["cert_ids"] do
      ids when is_list(ids) -> Enum.reject(ids, &(&1 == ""))
      "" -> []
      id when is_binary(id) -> [id]
      _ -> []
    end
  end

  # The certificate picker is drawn only while Client certificate is ticked,
  # and posts an empty `cert_ids` entry whenever it is. A change sent while it
  # was not drawn (ticking the method itself) has no `cert_ids`: the ticks
  # the form had stand, so a certificate already bound to the user is not
  # shown unticked and released on save.
  defp keep_cert_ids(form_params, _previous) when is_map_key(form_params, "cert_ids"),
    do: form_params

  defp keep_cert_ids(form_params, previous),
    do: Map.put(form_params, "cert_ids", Map.get(previous || %{}, "cert_ids", []))

  defp count_client_certificates(proxy_user_id, tenant_id, current_user) do
    ProxyClientCertificate
    |> Ash.Query.new()
    |> Ash.Query.do_filter(proxy_user_id: proxy_user_id)
    |> Ash.count(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.error(
          "Failed to count client certificates for proxy user #{proxy_user_id}: #{inspect(error)}"
        )

        0
    end
  end

  defp load_version_data(socket, tenant_id) do
    # By id, not the `@tenant` struct assigned at mount: the setting can be
    # lowered on the Storage tab of this same LiveView, and the struct would
    # keep offering versions the pruner has since deleted.
    limit = CompiledVersions.limit(tenant_id)

    {available_versions, active_versions} =
      case TestsStorage.get_compilation_status(tenant_id) do
        {:ok, status} ->
          available =
            (status.available_versions_by_type || %{})
            |> Map.new(fn {type, versions} ->
              {type, CompiledVersions.recent(versions, nil, limit)}
            end)

          active = status.active_versions || %{}
          {available, active}

        _ ->
          {%{}, %{}}
      end

    {pipeline_available_versions, pipeline_active_version} =
      case CompilationStatus.get_compilation_status_by_tenant(tenant_id,
             actor: AlterneraProxy.SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, [status | _]} ->
          {status.available_versions || [], status.active_version}

        _ ->
          {[], nil}
      end

    socket
    |> assign(:available_versions, available_versions)
    |> assign(:active_versions, active_versions)
    |> assign(
      :pipeline_available_versions,
      CompiledVersions.recent(pipeline_available_versions, nil, limit)
    )
    |> assign(:pipeline_active_version, pipeline_active_version)
  end

  # Each proxy-user row renders a mock/spy/pipeline <select> with one <option> per
  # available version, so the version list is multiplied by the row count here in
  # a way it is not on the pipelines or tests pages. Retention bounds it (see
  # `CompiledVersions`); a tenant that turns pruning off gets every version on
  # every row, which is what turning it off asks for.
  # Options for one row's select: the capped list, plus this row's pinned
  # version when it is older than the window. `nil` (tenant default) and `0`
  # (interpreted) have their own static options in the template.
  defp version_options(available, selected) when is_integer(selected) and selected > 0 do
    if selected in available, do: available, else: Enum.sort([selected | available], :desc)
  end

  defp version_options(available, _selected), do: available

  # Async loading using send_update to avoid blocking UI
  defp load_proxy_users_async(socket) do
    component_module = __MODULE__
    component_id = socket.assigns.id
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    # Capture the parent LiveView PID for send_update/3
    parent_pid = self()

    Task.start(fn ->
      proxy_users = fetch_proxy_users(tenant, current_user)

      # send_update/3 required when calling from outside the LiveView process
      Phoenix.LiveView.send_update(parent_pid, component_module, %{
        id: component_id,
        __async_proxy_users__: proxy_users
      })
    end)

    assign(socket, :loading, true)
  end

  # Fetch proxy users with stats using efficient GROUP BY query
  defp fetch_proxy_users(tenant, current_user) do
    query =
      ProxyUser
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
        :mock_version,
        :spy_version,
        :compiled_pipelines_version
      ])
      |> Ash.Query.load(ip_addresses: Ash.Query.select(ProxyIpAddress, [:id, :ip_address]))
      # Registered-certificate indicator (029): ids only — cheap, and the
      # row just needs "has any" plus a count.
      |> Ash.Query.load(client_certificates: Ash.Query.select(ProxyClientCertificate, [:id]))
      # API keys: ids only, for the row's key count and whether the keys
      # button shows on an install whose licence has lapsed.
      |> Ash.Query.load(api_keys: Ash.Query.select(ProxyUserApiKey, [:id]))

    case Ash.read(query, actor: current_user, tenant: tenant.id) do
      {:ok, results} ->
        # Fetch stats for all proxy users in a single efficient query
        stats = fetch_proxy_user_stats(tenant.id)
        subject_counts = jwt_subject_counts(tenant.id, current_user)

        # Merge stats into proxy users
        Enum.map(results, fn user ->
          user_stats = Map.get(stats, user.id, %{total_requests: 0, last_used_at: nil})

          user
          |> Map.put(:total_requests, user_stats.total_requests)
          |> Map.put(:last_used_at, user_stats.last_used_at)
          |> Map.put(:client_certificate_count, length(user.client_certificates || []))
          |> Map.put(:api_key_count, length(user.api_keys || []))
          |> Map.put(:jwt_subject_count, Map.get(subject_counts, user.id, 0))
        end)

      {:error, error} ->
        Logger.error("Failed to load proxy users: #{inspect(error)}")
        []
    end
  end

  # Efficient single query for all proxy user stats (bounded to last 24 hours).
  # The PK (tenant_id, id) covers this query — UUIDv7 id encodes time,
  # so the id bound provides partition pruning.
  defp fetch_proxy_user_stats(tenant_id) do
    cutoff_id =
      UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -24, :hour))

    sql = """
    SELECT proxy_user_id, COUNT(*) as total_requests, MAX(requested_at) as last_used_at
    FROM http_exchanges
    WHERE tenant_id = $1 AND proxy_user_id IS NOT NULL
      AND id >= $2::uuid
    GROUP BY proxy_user_id
    """

    # Convert UUIDs to binary format for Postgrex — both `$1` and `$2` bind as
    # `uuid`, so Postgrex needs the 16-byte binary, not the string form.
    # (UUIDv7.from_datetime/1 returns a string, so cutoff_id must be dumped too.)
    {:ok, tenant_uuid_binary} = Ecto.UUID.dump(to_string(tenant_id))
    {:ok, cutoff_id_binary} = Ecto.UUID.dump(to_string(cutoff_id))

    case AlterneraProxy.Repo.query(sql, [tenant_uuid_binary, cutoff_id_binary]) do
      {:ok, %{rows: rows}} ->
        rows
        |> Enum.into(%{}, fn [proxy_user_id_binary, total_requests, last_used_at] ->
          # Convert binary UUID to string to match Ash model IDs
          {:ok, proxy_user_id} = Ecto.UUID.load(proxy_user_id_binary)
          {proxy_user_id, %{total_requests: total_requests, last_used_at: last_used_at}}
        end)

      {:error, error} ->
        Logger.error("Failed to fetch proxy user stats: #{inspect(error)}")
        %{}
    end
  end

  # Parse version string: "" -> nil, "0" -> 0, "N" -> N
  defp parse_version(""), do: nil
  defp parse_version(version_str), do: String.to_integer(version_str)

  # Map version type string to the corresponding proxy user attribute
  defp version_type_to_attr("mock"), do: :mock_version
  defp version_type_to_attr("spy"), do: :spy_version
  defp version_type_to_attr("pipeline"), do: :compiled_pipelines_version

  # Persist the version update and refresh caches/modules on success
  defp apply_user_version_update(
         socket,
         proxy_user,
         attr_key,
         version,
         type,
         tenant_id,
         current_user
       ) do
    case ProxyUser.update(proxy_user, %{attr_key => version},
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, _updated} ->
        Authenticator.invalidate_proxy_user_cache(proxy_user.id)
        eagerly_load_version_module(type, tenant_id, version)

        socket = load_proxy_users_async(socket)
        notify_parent({:success, "#{String.capitalize(type)} version updated"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update user version: #{inspect(error)}")
        notify_parent({:error, "Failed to update version"})
        {:noreply, socket}
    end
  end

  # Eagerly load the module if a specific (non-zero) version was selected
  defp eagerly_load_version_module(_type, _tenant_id, version)
       when not is_integer(version) or version <= 0,
       do: :ok

  defp eagerly_load_version_module("pipeline", tenant_id, version) do
    PipelinesRuntime.load_module(tenant_id, version)
  end

  defp eagerly_load_version_module(type, tenant_id, version) do
    test_type = String.to_existing_atom(type)
    TestsRuntime.load_module(tenant_id, test_type, version)
  end

  defp get_proxy_user(proxy_user_id, tenant_id, current_user) do
    query =
      ProxyUser
      |> Ash.Query.filter(id == ^proxy_user_id)
      # :password_hash is needed by the :update action's "newly adds :password"
      # detection (it compares against the "not_used" sentinel on
      # changeset.data) — without selecting it here the edit flow would never
      # mint a password. It is never rendered.
      |> Ash.Query.select([
        :id,
        :display_name,
        :username,
        :active,
        :auth_methods,
        :auth_match,
        :password_hash,
        :tenant_id,
        # Prefills the edit modal's box, and has to be loaded for unticking
        # it to land, for the same reason as the pins below.
        :test_control_headers,
        :relay_client_address,
        :pipelines_may_act_as,
        # Prefills the Groups field, and has to be loaded for an edit of it
        # to land, for the same reason as the pins below.
        :groups,
        :token_scopes,
        :allowed_networks,
        :all_reverse_sites,
        :reverse_site_ids,
        # Prefills the Usage plan select, and has to be loaded for No plan
        # to land, for the same reason as the pins below.
        :usage_plan_id,
        # The pins must be loaded for a CLEAR to land: Ash drops a change to
        # nil on an attribute the record was read without, so with these
        # unselected "Tenant Default" reported success and wrote nothing.
        :mock_version,
        :spy_version,
        :compiled_pipelines_version
      ])

    case Ash.read_one(query, actor: current_user, tenant: tenant_id) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, proxy_user} -> {:ok, proxy_user}
      error -> error
    end
  end

  defp load_proxy_user_ip_addresses(proxy_user_id, tenant_id, current_user) do
    query =
      ProxyIpAddress
      |> Ash.Query.filter(proxy_user_id == ^proxy_user_id)
      |> Ash.Query.select([:id, :ip_address, :description, :active, :tenant_id])
      |> Ash.Query.load([:total_requests, :last_used_at])

    case Ash.read(query, actor: current_user, tenant: tenant_id) do
      {:ok, addresses} -> addresses
      _ -> []
    end
  end

  defp find_and_toggle_ip_address(ip_id, ip_addresses, current_user) do
    case Enum.find(ip_addresses, &(&1.id == ip_id)) do
      nil ->
        {:error, :not_found}

      ip_address ->
        ProxyIpAddress.update(
          ip_address,
          %{active: !ip_address.active},
          actor: current_user,
          tenant: ip_address.tenant_id
        )
    end
  end

  defp find_and_delete_ip_address(ip_id, ip_addresses, current_user) do
    case Enum.find(ip_addresses, &(&1.id == ip_id)) do
      nil ->
        {:error, :not_found}

      ip_address ->
        case ProxyIpAddress.destroy(
               ip_address,
               actor: current_user,
               tenant: ip_address.tenant_id
             ) do
          :ok -> {:ok, ip_address}
          error -> error
        end
    end
  end

  # The code interface returns an `Ash.Error.Invalid` rather than the
  # changeset, so both shapes are read. A message keeps its `%{var}`
  # placeholders until it is formatted; they are filled in here.
  defp format_changeset_errors(%{errors: errors}) when is_list(errors) and errors != [] do
    Enum.map_join(errors, ", ", &format_error/1)
  end

  defp format_changeset_errors(_), do: "Unknown error"

  # A group name the resource's pattern refuses: name the offending entry
  # instead of printing the regex.
  defp format_error(%{field: :groups, value: value, vars: vars} = error)
       when is_list(value) and is_list(vars) do
    with index when is_integer(index) <- Keyword.get(vars, :index),
         name when is_binary(name) <- Enum.at(value, index) do
      "groups: \"#{name}\" is not a valid group name (lower-case letters, digits, " <>
        "'.', '_' and '-', starting with a letter or digit, up to 64 characters)"
    else
      _ -> format_error(Map.delete(error, :value))
    end
  end

  defp format_error(%{field: field, message: message} = error)
       when not is_nil(field) and is_binary(message),
       do: "#{field}: #{interpolate_error_vars(message, Map.get(error, :vars))}"

  defp format_error(%{message: message} = error) when is_binary(message),
    do: interpolate_error_vars(message, Map.get(error, :vars))

  defp format_error(_), do: "Unknown error"

  defp interpolate_error_vars(message, vars) when is_list(vars) do
    Enum.reduce(vars, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string(value))
    end)
  end

  defp interpolate_error_vars(message, _vars), do: message

  defp format_auth_method(:password), do: "Password"
  defp format_auth_method(:api_key), do: "API key"
  defp format_auth_method(:jwt), do: "Issuer token"
  defp format_auth_method(:ip), do: "IP"
  defp format_auth_method(:client_cert), do: "Cert"
  defp format_auth_method(other), do: to_string(other)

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

  attr :client_auth, :boolean,
    default: false,
    doc: "licensed client auth: offer the methods only a reverse site checks"

  # How the user proves who it is, at both doors (`Accounts.SignInMethods`),
  # and how the methods combine, for the create and edit modals. Each
  # checkbox is paired with a hidden "false" input so unchecked boxes still
  # submit a value. Without the client auth licence the reverse-only methods
  # are not offered, and a hidden input keeps what the user has.
  defp auth_methods_fields(assigns) do
    assigns = assign(assigns, :rows, @method_rows)

    ~H"""
    <div id={"#{@id_prefix}_sign_in"}>
      <span class="block text-sm font-medium text-gray-700 dark:text-gray-300">
        How this user signs in <span class="text-red-600 dark:text-red-300">*</span>
      </span>
      <p id={"#{@id_prefix}_methods_hint"} class="mt-0.5 text-xs text-gray-500 dark:text-gray-300">
        What proves who the caller is. Each door checks the methods it can.
      </p>
      <div class="mt-2 space-y-2">
        <%= for {key, method, label, where} <- @rows do %>
          <%= if @client_auth or method not in [:api_key, :jwt] do %>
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
          <% else %>
            <input type="hidden" name={"#{@name}[#{key}]"} value={@form[key] || "false"} />
          <% end %>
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
        Per door: Any lets one method that door checks sign the user in; All asks for every
        ticked method that door checks. An API key and an issuer's token share a header, so
        under All either one counts.
      </p>
    </div>

    <%= if @form["method_client_cert"] == "true" do %>
      <div id={"#{@id_prefix}-certificates"}>
        <span class="block text-sm font-medium text-gray-700 dark:text-gray-300">
          Certificates for this user
        </span>
        <%= if @assignable_certificates == [] do %>
          <p
            id={"#{@id_prefix}-no-cert-warning"}
            class="mt-2 text-xs text-amber-600 dark:text-amber-400"
          >
            No certificate available to assign — this user cannot authenticate this way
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
            Unassigned certificates, plus any already assigned to this user. Unchecking one
            releases it for another user; it is not deleted.
          </p>
        <% end %>
      </div>
    <% end %>
    <%= if @form["method_client_cert"] == "true" and @form["auth_match"] == "all" do %>
      <p id={"#{@id_prefix}-tls-only-note"} class="text-xs text-gray-500 dark:text-gray-300">
        Note: with "all" matching and a client certificate required, this user can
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
          Pipelines may act as this user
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
    "Lets a pipeline's Request step call the forward side as this user. " <>
      "Forward-side pipelines matched on this user add the called service's credentials."
  end

  defp test_control_headers_hint do
    "Lets this user's requests create, update and delete tests with the " <>
      "ALTERNERA-PROXY-TEST-* headers."
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true

  # The Groups field of the create and edit modals: comma-separated names,
  # parsed by `parse_groups/1` on submit. The call sites render it only while
  # `@client_auth_licensed?` holds.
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

  # The Token scopes field of the create and edit modals, rendered like
  # Groups only while `@client_auth_licensed?` holds.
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
        The scopes the tenant's token endpoint may grant this user, separated by spaces or
        commas; a token request that names none gets them all. At most 32, without quotes or
        backslashes.
      </p>
    </div>
    """
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true

  # The Only from field (`allowed_networks`) of the create and edit modals, rendered like
  # Groups only while `@client_auth_licensed?` holds.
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
        Where this user may call from, whatever signed it in: a request from anywhere else
        is refused with 403. Empty: from anywhere. IP addresses or CIDR blocks, separated by
        commas or spaces; at most 32. Never signs anyone in; several users may share a
        network.
      </p>
    </div>
    """
  end

  defp groups_hint do
    "Comma-separated. A pipeline's Caller group condition matches requests from users " <>
      "in the group it names. Each name: lower-case letters, digits, '.', '_' and '-', " <>
      "starting with a letter or digit, up to 64 characters; at most 32 groups."
  end

  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :id_prefix, :string, required: true
  attr :reverse_sites, :list, required: true

  # Where the user's API keys sign in, in the create and edit modals. The call
  # sites render it only while `@client_auth_licensed?` holds. Both inputs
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
        Where this user's API keys sign in. A site asks for sign-in in its own settings.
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

  # The usage plan of the create and edit modals. The call sites render it
  # only while `@client_auth_licensed?` holds; `usage_plan_change/2` reads it.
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
        help="How much this user may send, at the forward door and at each reverse site, counted apart per site. No plan: a reverse site's plan for signed-in callers applies there. Plans are made in the Usage plans section of the Reverse Sites tab."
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
  # `lapsed` adds the note for a box that is shown because the user still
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
    "Lets a connection that authenticates as this user over the companion relay's channel " <>
      "say which client it is carrying; that address is then recorded as the client's. " <>
      "Without it the address the proxy sees is recorded. Switch it on for the user the " <>
      "relay itself connects as."
  end

  # The relay channel needs the `:secure_relay` licence feature, so the box is
  # offered only while that is on. The one exception follows the version
  # pins: a user that already HOLDS the flag keeps the box in its edit modal,
  # so a flag set while licensed can still be seen and switched off. The
  # create modal passes `nil` for the user.
  defp relay_client_address_offered?(true, _editing_proxy_user), do: true

  defp relay_client_address_offered?(false, editing_proxy_user) do
    is_map(editing_proxy_user) and Map.get(editing_proxy_user, :relay_client_address) == true
  end

  # Read when the tab mounts and again each time a modal opens, so a modal
  # agrees with the licence of the moment it was opened.
  defp assign_secure_relay_licensed(socket) do
    assign(
      socket,
      :secure_relay_licensed?,
      AlterneraProxy.Licensing.feature_enabled?(:secure_relay)
    )
  end

  # Read when the tab mounts and again each time a modal opens, like the
  # relay licence above: the Groups field is offered only while it is on.
  defp assign_client_auth_licensed(socket) do
    assign(
      socket,
      :client_auth_licensed?,
      AlterneraProxy.Licensing.feature_enabled?(:client_auth)
    )
  end

  # The full selectors need the licence AND something to select. The licence is
  # read once per update into `@compiled_versions_licensed?` so every row of a
  # render agrees with `lapsed_version_pins/2`.
  defp has_any_versions?(false, _available_versions, _rule_available_versions), do: false

  defp has_any_versions?(true, available_versions, pipeline_available_versions)
       when is_map(available_versions) do
    Enum.any?(available_versions, fn {_type, versions} -> versions != [] end) or
      pipeline_available_versions != []
  end

  defp has_any_versions?(true, _, pipeline_available_versions),
    do: pipeline_available_versions != []

  defp assign_compiled_versions_licensed(socket) do
    assign(
      socket,
      :compiled_versions_licensed?,
      AlterneraProxy.Licensing.feature_enabled?(:compiled_proxy_users)
    )
  end

  # Pins a user still HOLDS after licensing stopped covering per-user versions.
  # The data plane keeps honouring a stored pin, and clearing one is never
  # gated (see the ProxyUser policy), so the row keeps a reduced selector for
  # exactly these: `{type, label, pinned_version}`. Empty while licensed — the
  # full selectors cover it — and for a user without pins.
  defp lapsed_version_pins(_user, true), do: []

  defp lapsed_version_pins(user, false) do
    for {type, label, attr} <- [
          {"mock", "Mock", :mock_version},
          {"spy", "Spy", :spy_version},
          {"pipeline", "Pipeline", :compiled_pipelines_version}
        ],
        version = Map.get(user, attr),
        not is_nil(version) do
      {type, label, version}
    end
  end

  defp any_lapsed_version_pins?(_users, true), do: false

  defp any_lapsed_version_pins?(users, false) do
    Enum.any?(users, &(lapsed_version_pins(&1, false) != []))
  end

  defp pinned_version_label(0), do: "Interpreted (pinned)"
  defp pinned_version_label(version), do: "v#{version} (pinned)"
end
