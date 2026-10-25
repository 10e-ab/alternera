defmodule ReactiveProxyWeb.TenantShow.ProxyUsersTab do
  @moduledoc """
  LiveComponent for managing proxy users in tenant settings.
  Loads data asynchronously to avoid blocking the UI.
  """

  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.Components.Clipboard, only: [clipboard: 1]
  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.{ProxyIpAddress, ProxyUser, TenantRole}
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Pipelines.CompilationStatus
  alias ReactiveProxy.Pipelines.Runtime, as: PipelinesRuntime
  alias ReactiveProxy.Policies.SuperAdminCheck
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SSL.ProxyClientCertificate
  alias ReactiveProxy.Testing.{TestsRuntime, TestsStorage}
  alias ReactiveProxyWeb.Live.Shared.{CompiledVersions, Pagination}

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
        ReactiveProxy.Licensing.feature_enabled?(:secure_ingress)
      )
      |> assign(:managing_ip_user, nil)
      |> assign(:managing_ip_addresses, [])
      |> assign(:can_claim_ip, false)
      |> assign(:ip_error, nil)
      |> assign(:available_versions, %{})
      |> assign(:active_versions, %{})
      |> assign(:pipeline_available_versions, [])
      |> assign(:pipeline_active_version, nil)
      |> assign_compiled_versions_licensed()
      |> assign_secure_relay_licensed()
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
      |> assign_can_grant_pipelines()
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
          "method_client_cert" => to_string(:client_cert in proxy_user.auth_methods),
          "auth_match" => Atom.to_string(proxy_user.auth_match),
          "test_control_headers" => to_string(proxy_user.test_control_headers == true),
          "pipelines_may_act_as" => to_string(proxy_user.pipelines_may_act_as == true),
          "relay_client_address" => to_string(proxy_user.relay_client_address == true)
        }

        assignable = offerable_certificates(socket, proxy_user.id)

        socket =
          socket
          |> assign_secure_relay_licensed()
          |> assign_can_grant_pipelines()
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
    {:noreply, assign(socket, :edit_proxy_user_form, form_params)}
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
         not ReactiveProxy.Licensing.feature_enabled?(:compiled_proxy_users) do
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
      "method_ip" => "false",
      "method_client_cert" => "false",
      "auth_match" => "any",
      "test_control_headers" => "false",
      "pipelines_may_act_as" => "false",
      "relay_client_address" => "false"
    }
  end

  # HTML checkboxes don't submit when unchecked — each checkbox is paired with
  # a hidden "false" input, so every method key is always present as
  # "true"/"false". Filtering on == "true" is robust to missing keys too.
  defp parse_auth_methods(form_params) do
    [
      {"method_password", :password},
      {"method_ip", :ip},
      {"method_client_cert", :client_cert}
    ]
    |> Enum.filter(fn {key, _method} -> form_params[key] == "true" end)
    |> Enum.map(fn {_key, method} -> method end)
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
        if ReactiveProxy.Licensing.feature_enabled?(:secure_relay),
          do: %{relay_client_address: true},
          else: %{}

      _ ->
        %{}
    end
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
    if :password in auth_methods do
      "Proxy user created! Save these credentials - the password won't be shown again."
    else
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
      ids when is_list(ids) -> ids
      id when is_binary(id) -> [id]
      _ -> []
    end
  end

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
             actor: ReactiveProxy.SystemActor.new(),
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
        :mock_version,
        :spy_version,
        :compiled_pipelines_version
      ])
      |> Ash.Query.load(ip_addresses: Ash.Query.select(ProxyIpAddress, [:id, :ip_address]))
      # Registered-certificate indicator (029): ids only — cheap, and the
      # row just needs "has any" plus a count.
      |> Ash.Query.load(client_certificates: Ash.Query.select(ProxyClientCertificate, [:id]))

    case Ash.read(query, actor: current_user, tenant: tenant.id) do
      {:ok, results} ->
        # Fetch stats for all proxy users in a single efficient query
        stats = fetch_proxy_user_stats(tenant.id)

        # Merge stats into proxy users
        Enum.map(results, fn user ->
          user_stats = Map.get(stats, user.id, %{total_requests: 0, last_used_at: nil})

          user
          |> Map.put(:total_requests, user_stats.total_requests)
          |> Map.put(:last_used_at, user_stats.last_used_at)
          |> Map.put(:client_certificate_count, length(user.client_certificates || []))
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

    case ReactiveProxy.Repo.query(sql, [tenant_uuid_binary, cutoff_id_binary]) do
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

  defp format_changeset_errors(%Ash.Changeset{errors: errors}) when errors != [] do
    Enum.map_join(errors, ", ", fn error ->
      case error do
        %{field: field, message: message} -> "#{field}: #{message}"
        %{message: message} -> message
        _ -> "Unknown error"
      end
    end)
  end

  defp format_changeset_errors(_), do: "Unknown error"

  defp format_auth_method(:password), do: "Password"
  defp format_auth_method(:ip), do: "IP"
  defp format_auth_method(:client_cert), do: "Cert"
  defp format_auth_method(other), do: to_string(other)

  defp format_auth_match(:all), do: "all of"
  defp format_auth_match(_), do: "any of"

  # Summary line for the one-time credentials box, e.g. "Password" or
  # "all of: Password + Cert".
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

  # Shared auth-method checkboxes + any/all control for the create and edit
  # modals. Each checkbox is paired with a hidden "false" input so unchecked
  # boxes still submit a value.
  defp auth_methods_fields(assigns) do
    ~H"""
    <div>
      <span class="block text-sm font-medium text-gray-700 dark:text-gray-300">
        Authentication Methods <span class="text-red-600 dark:text-red-300">*</span>
      </span>
      <div class="mt-2 space-y-2">
        <label class="flex items-center gap-2">
          <input type="hidden" name={"#{@name}[method_password]"} value="false" />
          <input
            type="checkbox"
            id={"#{@id_prefix}_method_password"}
            name={"#{@name}[method_password]"}
            value="true"
            checked={@form["method_password"] == "true"}
            class="h-4 w-4 rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">Password</span>
        </label>
        <label class="flex items-center gap-2">
          <input type="hidden" name={"#{@name}[method_ip]"} value="false" />
          <input
            type="checkbox"
            id={"#{@id_prefix}_method_ip"}
            name={"#{@name}[method_ip]"}
            value="true"
            checked={@form["method_ip"] == "true"}
            class="h-4 w-4 rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">IP address</span>
        </label>
        <label class="flex items-center gap-2">
          <input type="hidden" name={"#{@name}[method_client_cert]"} value="false" />
          <input
            type="checkbox"
            id={"#{@id_prefix}_method_client_cert"}
            name={"#{@name}[method_client_cert]"}
            value="true"
            checked={@form["method_client_cert"] == "true"}
            class="h-4 w-4 rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">Client certificate</span>
        </label>
      </div>
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
        Select at least one authentication method
      </p>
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
            class="h-4 w-4 border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">Any selected method (OR)</span>
        </label>
        <label class="flex items-center gap-2">
          <input
            type="radio"
            id={"#{@id_prefix}_auth_match_all"}
            name={"#{@name}[auth_match]"}
            value="all"
            checked={@form["auth_match"] == "all"}
            class="h-4 w-4 border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">All selected methods (AND)</span>
        </label>
      </div>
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
            <label :for={cert <- @assignable_certificates} class="flex items-center gap-2">
              <input
                type="checkbox"
                id={"#{@id_prefix}_cert_#{cert.id}"}
                name={"#{@name}[cert_ids][]"}
                value={cert.id}
                checked={cert.id in @selected_cert_ids}
                class="h-4 w-4 rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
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
          class="h-4 w-4 rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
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
          class="h-4 w-4 rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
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
      "REACTIVE-PROXY-TEST-* headers."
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
          class="h-4 w-4 rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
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
      ReactiveProxy.Licensing.feature_enabled?(:secure_relay)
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
      ReactiveProxy.Licensing.feature_enabled?(:compiled_proxy_users)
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
