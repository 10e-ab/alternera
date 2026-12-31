defmodule AlterneraWeb.Workbench.ClientItem do
  @moduledoc """
  A client's editor as a Workbench item (`AlterneraWeb.Workbench.Item`):
  everything about one client in one tab, where the Clients tab had an
  edit modal and three more for its IP addresses, API keys and token
  subjects, plus a row of buttons and selects.

  ## Keys

    * `"client:<tenant id>:<client id>"`: a saved client;
    * `"client:<tenant id>:new"`: a client not created yet, which becomes
      the saved client's key in place when it is created (`{:rekey, key}`).

  The tenant is in the key, not taken from the page: the tenant admin pages
  (`/tenants/<id>`) show a tenant that need not be the Workbench's, and a
  Workbench asked to open in another tenant clears itself
  (`WorkbenchLive`). The Clients tab opens these tabs in the page's
  tenant (`Workbench.open/3` with `tenant: :key`), and `load/2` reads the
  client as the signed-in user in the key's tenant, so the resource policies
  decide what it may see, as they do on the tab.

  ## The tab

  The editor's form, the client's credentials and what the editor offers
  (licences, roles) are the tab's state, read by `load/2` and kept by the
  component, which sends `{:client_item, key, state, effects}` to the
  Workbench after every change (`handle_info/3`). Switching to another tab
  and back keeps unsaved edits. A password or API key shown once is dropped
  when the tab stops being drawn (`deactivate/1`), as closing the modals
  that showed them did.

  The form is several small forms, one per section and one per sign-in
  method, each posting its own fields to the same `change` event, which
  merges them; Save writes what they hold. The credential forms (a new API
  key, a token subject, an IP address) sit between them and act at once.

  Close with unsaved changes asks first (`request_close/1`); the footer
  holds Save, or the question while it asks. Saving tells the pages listing
  the tenant's clients (`ClientForm.broadcast_changed/1`).
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  import AlterneraWeb.Components.EnabledSwitch, only: [enabled_switch: 1, switch_button: 1]
  import AlterneraWeb.Components.SectionJump, only: [section_jump: 1]

  alias Alternera.Accounts.Client
  alias Alternera.Accounts.ClientApiKey
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.GuestLive.Client, as: GuestClient
  alias AlterneraWeb.TenantShow.{ClientForm, ClientUsage}
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.EditorActions

  @log "[Workbench.ClientItem]"

  # The sections, in order: DOM id suffix and the label of the list beside them.
  @sections [
    {"sign-in", "Sign-in"},
    {"access", "Access"},
    {"permissions", "Permissions"},
    {"environment", "Environment"},
    {"overrides", "Overrides"},
    {"usage", "Usage"},
    {"delete", "Delete"}
  ]

  # Where each method signs in, shorter than the modal's line.
  @method_hints %{
    password: "Forward proxy port",
    api_key: "Reverse sites and the token endpoint",
    jwt: "Reverse sites, for this client's issuer subjects",
    client_cert: "Forward proxy port and reverse sites",
    ip: "Forward proxy port, and reverse sites that accept Client address"
  }

  @empty_client_secret %{"name" => "", "existing_id" => "", "expires_on" => ""}

  @pin_types [
    {"mock", "Mock", :mock_version},
    {"spy", "Spy", :spy_version}
  ]

  # ---- Keys ------------------------------------------------------------------

  @doc "The key of `client_id`'s tab in `tenant_id`; `:new` for a client not created yet."
  @spec key(String.t(), String.t() | :new) :: String.t()
  def key(tenant_id, :new), do: "client:#{tenant_id}:new"
  def key(tenant_id, client_id), do: "client:#{tenant_id}:#{client_id}"

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "client"

  # An editor: its frame is pinned from the first tab (`Tabs`).
  @impl Workbench.Item
  def pins_frame?, do: true

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  defp parse_id(id) do
    case String.split(id, ":") do
      [tenant_id, "new"] ->
        if uuid?(tenant_id), do: {tenant_id, :new}, else: :error

      [tenant_id, user_id] ->
        if uuid?(tenant_id) and uuid?(user_id), do: {tenant_id, user_id}, else: :error

      _other ->
        :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def path(id) do
    {tenant_id, client_id} = parse_id(id)
    {"/clients/#{client_id}", tenant_id: tenant_id}
  end

  @impl Workbench.Item
  def load(id, %{current_user: current_user}) do
    {tenant_id, user_id} = parse_id(id)

    case read_user(user_id, tenant_id, current_user) do
      {:ok, user} ->
        {:ok, new_state(tenant_id, user, current_user)}

      {:error, :not_found} ->
        {:error, "client #{user_id} not found in tenant #{tenant_id}"}

      {:error, error} ->
        {:error, "client #{user_id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_user(:new, _tenant_id, _current_user), do: {:ok, nil}

  defp read_user(user_id, tenant_id, current_user),
    do: ClientForm.get_client(user_id, tenant_id, current_user)

  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, user: nil}), do: key(tenant_id, :new)
  def key(%{tenant_id: tenant_id, user: user}), do: key(tenant_id, user.id)

  @impl Workbench.Item
  def title(%{user: nil}), do: "New client"
  def title(%{user: user}), do: user.display_name

  @impl Workbench.Item
  def heading(%{user: nil}), do: "New client"
  def heading(%{user: user}), do: "Client · " <> user.display_name

  @impl Workbench.Item
  def request_close(%{state: state}) do
    if dirty?(state), do: {:ask, %{state | close_warning: true}}, else: :close
  end

  @impl Workbench.Item
  def closing?(state), do: state.close_warning

  # Shown once: what was revealed goes with the drawn tab.
  @impl Workbench.Item
  def deactivate(%{state: state}),
    do: %{state | reveal: nil, show_password: false, new_api_key: nil, close_warning: false}

  # The component's change: the tab's next state and what the Workbench does.
  @impl Workbench.Item
  def handle_info({:client_item, key, state, effects}, %{key: key}, _ctx),
    do: {:ok, state, effects}

  def handle_info(_message, _tab, _ctx), do: :unhandled

  @doc """
  The footer: Save (with Discard while there are unsaved changes), or the
  question Close asks while the tab has unsaved changes. The frame's Close
  is beside it.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :any, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl Workbench.Item
  def actions(assigns) do
    # Called as a function with a plain map (`WorkbenchLive`), not as a
    # component: no change tracking to keep.
    assigns =
      Map.merge(assigns, %{
        id_prefix: Workbench.pane_id("wb-client", assigns.pane),
        dirty?: dirty?(assigns.state)
      })

    # One row: the footer lays its children out right to left
    # (`flex-row-reverse`), with Close after them.
    ~H"""
    <div
      :if={@state.close_warning}
      id={@id_prefix <> "-close-warning"}
      role="alertdialog"
      class="flex flex-wrap items-center gap-2"
    >
      <span id={@id_prefix <> "-close-question"} class="text-sm text-gray-700 dark:text-gray-300">
        Discard your unsaved changes?
      </span>
      <button
        type="button"
        id={@id_prefix <> "-keep-editing"}
        phx-click="keep_editing"
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
      >
        Keep editing
      </button>
      <button
        type="button"
        id={@id_prefix <> "-discard-close"}
        phx-click="discard_and_close"
        phx-target={@target}
        class="alternera-btn alternera-btn-danger w-full sm:w-auto"
      >
        Discard and close
      </button>
    </div>
    <EditorActions.editor_actions
      :if={not @state.close_warning}
      id_prefix={@id_prefix}
      target={@target}
      dirty?={@dirty?}
      saved?={@state.user != nil}
      can_save?={true}
      save_label={if(@state.user, do: "Save", else: "Create client")}
    >
    </EditorActions.editor_actions>
    """
  end

  # ---- State -----------------------------------------------------------------

  # Everything the editor shows, read as `current_user` in `tenant_id`.
  defp new_state(tenant_id, user, current_user) do
    licences = %{
      secure_relay: Alternera.Licensing.feature_enabled?(:secure_relay),
      secure_ingress: Alternera.Licensing.feature_enabled?(:secure_ingress),
      compiled_versions: Alternera.Licensing.feature_enabled?(:compiled_clients)
    }

    certificates =
      ClientForm.offerable_certificates(
        licences.secure_ingress,
        tenant_id,
        current_user,
        user && user.id
      )

    saved_form = saved_form(user, certificates)

    %{
      tenant_id: tenant_id,
      user: user,
      form: saved_form,
      saved_form: saved_form,
      error: nil,
      close_warning: false,
      reveal: nil,
      show_password: false,
      licences: licences,
      can_grant_pipelines: ClientForm.can_grant_pipelines?(current_user, tenant_id),
      certificates: certificates,
      reverse_sites: ClientForm.load_reverse_sites(tenant_id, current_user),
      usage_plans: ClientForm.load_usage_plans(tenant_id, current_user),
      environments: EnvironmentTag.stages(tenant_id, current_user),
      versions: ClientForm.version_data(tenant_id),
      new_api_key: nil,
      api_key_form: %{"name" => "", "expires_on" => ""},
      api_key_error: nil,
      client_secret_form: @empty_client_secret,
      client_secret_error: nil,
      client_secret_round: 0,
      jwt_subject_form: %{"trusted_issuer_id" => "", "subject" => ""},
      jwt_subject_error: nil,
      ip_error: nil
    }
    |> Map.merge(credentials(tenant_id, user, current_user))
    |> Map.merge(plan_usage(tenant_id, user, current_user))
  end

  # What the client has used of its usage plan (spec 068 S6), read when the
  # tab opens and after a reset: nothing for a client without a plan.
  defp plan_usage(tenant_id, user, current_user) do
    case user && user.usage_plan_id do
      nil ->
        %{usage_plan: nil, plan_usage: nil, usage_site_names: %{}, can_reset_usage: false}

      plan_id ->
        plan = ClientUsage.get_plan(tenant_id, plan_id, current_user)

        %{
          usage_plan: plan,
          plan_usage: plan && ClientUsage.load(tenant_id, ClientUsage.user_key(user.id), plan),
          usage_site_names: ClientUsage.site_names(tenant_id, current_user),
          can_reset_usage: ClientUsage.can_reset?(current_user, tenant_id)
        }
    end
  end

  # The usage section read again: the request counts and the plan usage, as
  # traffic goes on while the tab stays open.
  defp read_usage(%{user: user, tenant_id: tenant_id} = state, current_user) do
    state
    |> Map.put(:stats, ClientForm.request_stats(tenant_id, user.id))
    |> Map.merge(plan_usage(tenant_id, user, current_user))
  end

  # The client's credentials and usage: nothing yet for a client not created.
  defp credentials(_tenant_id, nil, _current_user) do
    %{
      api_keys: [],
      key_log: [],
      jwt_subjects: [],
      issuers: [],
      ip_addresses: [],
      can_claim_ip: false,
      stats: %{total_requests: 0, last_used_at: nil}
    }
  end

  defp credentials(tenant_id, user, current_user) do
    %{
      api_keys: ClientForm.load_api_keys(user.id, tenant_id, current_user),
      key_log: ClientForm.load_key_log(user.id, tenant_id, current_user),
      jwt_subjects: ClientForm.load_jwt_subjects(user.id, tenant_id, current_user),
      issuers: ClientForm.load_trusted_issuers(tenant_id, current_user),
      ip_addresses: ClientForm.load_ip_addresses(user.id, tenant_id, current_user),
      can_claim_ip: ClientForm.can_claim_ip?(current_user, tenant_id, user.id),
      stats: ClientForm.request_stats(tenant_id, user.id)
    }
  end

  # The form as the client is stored: its fields, the certificates bound to it
  # and its version pins (`""` the tenant's default).
  defp saved_form(user, certificates) do
    base = if user, do: ClientForm.form_for(user), else: ClientForm.default_form()

    pins =
      Map.new(@pin_types, fn {type, _label, attr} ->
        {"#{type}_version", pin_value(user && Map.get(user, attr))}
      end)

    base
    |> Map.merge(pins)
    |> Map.put("cert_ids", for(cert <- certificates, cert.assigned?, do: cert.id))
    |> normalize()
  end

  defp pin_value(nil), do: ""
  defp pin_value(version), do: to_string(version)

  # A posted form as the state keeps it: LiveView's `_unused_` markers out,
  # the empty partners of the lists out and the lists sorted, so a form is
  # equal to the stored one whenever it says the same.
  defp normalize(params) do
    params
    |> Enum.reject(fn {name, _value} -> String.starts_with?(name, "_unused_") end)
    |> Map.new(fn
      {name, values} when is_list(values) ->
        {name, values |> Enum.reject(&(&1 == "")) |> Enum.sort()}

      pair ->
        pair
    end)
  end

  defp dirty?(state), do: state.form != state.saved_form

  # ---- Component -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: current_user} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:pane, assigns[:pane] || 0)
     |> assign(:state, tab.state)
     |> assign(:current_user, current_user)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0) <> "client-")}
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"user" => params}, socket) do
    state = socket.assigns.state
    form = Map.merge(state.form, normalize(params))
    push_state(socket, %{state | form: form, error: nil})
  end

  def handle_event("set_auth_match", %{"match" => match}, socket) when match in ["any", "all"] do
    state = socket.assigns.state
    push_state(socket, %{state | form: Map.put(state.form, "auth_match", match)})
  end

  def handle_event("save", _params, socket), do: save(socket)

  def handle_event("discard", _params, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | form: state.saved_form, error: nil})
  end

  def handle_event("keep_editing", _params, socket),
    do: push_state(socket, %{socket.assigns.state | close_warning: false})

  def handle_event("discard_and_close", _params, socket),
    do: push_state(socket, socket.assigns.state, [:close])

  def handle_event("toggle_active", _params, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case Client.update(user, %{active: !user.active}, actor: current_user, tenant: tenant_id) do
      {:ok, _updated} ->
        ClientForm.broadcast_changed(tenant_id)
        word = if user.active, do: "deactivated", else: "activated"

        push_state(socket, refresh_user(state, current_user), [
          {:notify, :success, "#{user.display_name} #{word}"}
        ])

      {:error, error} ->
        Logger.error("#{@log} Failed to switch client #{user.id} on or off: #{inspect(error)}")

        push_state(socket, state, [{:notify, :error, "Failed to update the client's status"}])
    end
  end

  def handle_event("delete", _params, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case Client.destroy(user, actor: current_user, tenant: tenant_id) do
      :ok ->
        ClientForm.broadcast_changed(tenant_id)

        push_state(socket, state, [
          {:notify, :success, "Client #{user.display_name} deleted"},
          :close
        ])

      {:error, %Ash.Error.Invalid{errors: [%{message: message} | _]} = error}
      when is_binary(message) ->
        Logger.warning("#{@log} Client #{user.id} not deleted: #{inspect(error)}")
        push_state(socket, state, [{:notify, :error, message}])

      {:error, error} ->
        Logger.error("#{@log} Failed to delete client #{user.id}: #{inspect(error)}")

        push_state(socket, state, [
          {:notify, :warning,
           "Cannot delete this client. Deactivate it instead to keep its audit trail."}
        ])
    end
  end

  def handle_event("regenerate_password", _params, socket) do
    %{state: %{user: user} = state, current_user: current_user} = socket.assigns

    case Client.regenerate(user, actor: current_user) do
      {:ok, updated} ->
        ClientForm.broadcast_changed(state.tenant_id)

        push_state(socket, reveal(state, updated, "New password"), [
          {:notify, :success, "Password regenerated"}
        ])

      {:error, error} ->
        Logger.error("#{@log} Failed to regenerate the password of #{user.id}: #{inspect(error)}")
        push_state(socket, state, [{:notify, :error, "Failed to regenerate the password"}])
    end
  end

  def handle_event("toggle_password", _params, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | show_password: !state.show_password})
  end

  def handle_event("dismiss_reveal", _params, socket),
    do: push_state(socket, %{socket.assigns.state | reveal: nil, show_password: false})

  # ---- API keys ----

  def handle_event("api_key_form", %{"api_key" => params}, socket),
    do: push_state(socket, %{socket.assigns.state | api_key_form: params, api_key_error: nil})

  def handle_event("create_api_key", %{"api_key" => params}, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ClientForm.create_api_key(user.id, tenant_id, current_user, params) do
      {:ok, new_key} ->
        ClientForm.broadcast_changed(tenant_id)

        state = %{
          state
          | new_api_key: new_key,
            api_key_form: %{"name" => "", "expires_on" => ""},
            api_key_error: nil,
            api_keys: ClientForm.load_api_keys(user.id, tenant_id, current_user),
            key_log: ClientForm.load_key_log(user.id, tenant_id, current_user)
        }

        push_state(socket, state, [{:notify, :success, "API key created"}])

      {:error, message} ->
        push_state(socket, %{state | api_key_form: params, api_key_error: message})
    end
  end

  # The secret stays in the browser: no event puts it in the state.
  def handle_event("client_secret_form", %{"client_secret" => params}, socket) do
    push_state(socket, %{
      socket.assigns.state
      | client_secret_form: Map.delete(params, "secret"),
        client_secret_error: nil
    })
  end

  def handle_event("add_client_secret", %{"client_secret" => params}, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ClientForm.add_client_secret(user.id, tenant_id, current_user, params) do
      :ok ->
        ClientForm.broadcast_changed(tenant_id)

        state = %{
          state
          | client_secret_form: @empty_client_secret,
            client_secret_error: nil,
            client_secret_round: state.client_secret_round + 1,
            api_keys: ClientForm.load_api_keys(user.id, tenant_id, current_user),
            key_log: ClientForm.load_key_log(user.id, tenant_id, current_user)
        }

        push_state(socket, state, [{:notify, :success, "Client ID and secret added"}])

      {:error, message} ->
        push_state(socket, %{
          state
          | client_secret_form: Map.delete(params, "secret"),
            client_secret_error: message
        })
    end
  end

  def handle_event("toggle_api_key", %{"id" => key_id}, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ClientForm.toggle_api_key(key_id, state.api_keys, tenant_id, current_user) do
      {:ok, _key} ->
        state = %{
          state
          | api_keys: ClientForm.load_api_keys(user.id, tenant_id, current_user),
            key_log: ClientForm.load_key_log(user.id, tenant_id, current_user)
        }

        push_state(socket, state)

      {:error, error} ->
        Logger.error("#{@log} Failed to turn API key #{key_id} on or off: #{inspect(error)}")
        push_state(socket, state, [{:notify, :error, "Failed to update the API key"}])
    end
  end

  def handle_event("delete_api_key", %{"id" => key_id}, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ClientForm.delete_api_key(key_id, state.api_keys, tenant_id, current_user) do
      :ok ->
        ClientForm.broadcast_changed(tenant_id)

        state = %{
          state
          | api_keys: ClientForm.load_api_keys(user.id, tenant_id, current_user),
            key_log: ClientForm.load_key_log(user.id, tenant_id, current_user),
            new_api_key:
              if(match?(%{id: ^key_id}, state.new_api_key), do: nil, else: state.new_api_key)
        }

        push_state(socket, state, [{:notify, :success, "API key deleted"}])

      {:error, error} ->
        Logger.error("#{@log} Failed to delete API key #{key_id}: #{inspect(error)}")
        push_state(socket, state, [{:notify, :error, "Failed to delete the API key"}])
    end
  end

  def handle_event("dismiss_api_key", _params, socket),
    do: push_state(socket, %{socket.assigns.state | new_api_key: nil})

  # ---- Token subjects ----

  def handle_event("jwt_subject_form", %{"jwt_subject" => params}, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | jwt_subject_form: params, jwt_subject_error: nil})
  end

  def handle_event("create_jwt_subject", %{"jwt_subject" => params}, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ClientForm.create_jwt_subject(user.id, tenant_id, current_user, state.issuers, params) do
      :ok ->
        ClientForm.broadcast_changed(tenant_id)

        state = %{
          state
          | jwt_subject_form: %{
              "trusted_issuer_id" => params["trusted_issuer_id"] || "",
              "subject" => ""
            },
            jwt_subject_error: nil,
            jwt_subjects: ClientForm.load_jwt_subjects(user.id, tenant_id, current_user)
        }

        push_state(socket, state, [{:notify, :success, "Token subject added"}])

      {:error, message} ->
        push_state(socket, %{state | jwt_subject_form: params, jwt_subject_error: message})
    end
  end

  def handle_event("delete_jwt_subject", %{"id" => subject_id}, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ClientForm.delete_jwt_subject(subject_id, state.jwt_subjects, tenant_id, current_user) do
      :ok ->
        ClientForm.broadcast_changed(tenant_id)

        state = %{
          state
          | jwt_subjects: ClientForm.load_jwt_subjects(user.id, tenant_id, current_user)
        }

        push_state(socket, state, [{:notify, :success, "Token subject removed"}])

      {:error, error} ->
        Logger.error("#{@log} Failed to remove token subject #{subject_id}: #{inspect(error)}")
        push_state(socket, state, [{:notify, :error, "Failed to remove the token subject"}])
    end
  end

  # ---- IP addresses ----

  def handle_event("add_ip", %{"ip" => ip} = params, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ClientForm.add_ip_address(user.id, tenant_id, current_user, ip, params["description"]) do
      :ok ->
        ClientForm.broadcast_changed(tenant_id)

        state = %{
          state
          | ip_error: nil,
            ip_addresses: ClientForm.load_ip_addresses(user.id, tenant_id, current_user)
        }

        push_state(socket, state, [{:notify, :success, "IP address added"}])

      {:error, message} ->
        push_state(socket, %{state | ip_error: message})
    end
  end

  def handle_event("toggle_ip", %{"id" => ip_id}, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ClientForm.toggle_ip_address(ip_id, state.ip_addresses, current_user) do
      {:ok, _ip} ->
        ClientForm.broadcast_changed(tenant_id)

        state = %{
          state
          | ip_addresses: ClientForm.load_ip_addresses(user.id, tenant_id, current_user)
        }

        push_state(socket, state)

      {:error, error} ->
        Logger.error("#{@log} Failed to switch IP address #{ip_id}: #{inspect(error)}")
        push_state(socket, state, [{:notify, :error, "Failed to update the IP address"}])
    end
  end

  def handle_event("delete_ip", %{"id" => ip_id}, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ClientForm.delete_ip_address(ip_id, state.ip_addresses, current_user) do
      {:ok, _ip} ->
        ClientForm.broadcast_changed(tenant_id)

        state = %{
          state
          | ip_addresses: ClientForm.load_ip_addresses(user.id, tenant_id, current_user)
        }

        push_state(socket, state, [{:notify, :success, "IP address deleted"}])

      {:error, error} ->
        Logger.error("#{@log} Failed to delete IP address #{ip_id}: #{inspect(error)}")
        push_state(socket, state, [{:notify, :error, "Failed to delete the IP address"}])
    end
  end

  # ---- Usage ----

  # The page behind moves to the Monitor's connections of this client; the
  # Workbench minimises so it shows. The address names the client's tenant,
  # which need not be the reader's default one.
  def handle_event("open_live", _params, socket) do
    %{user: user, tenant_id: tenant_id} = socket.assigns.state
    query = %{"monitor_tab" => "connections", "client" => user.id, "tenant_id" => tenant_id}

    {:noreply, Workbench.navigate(socket, "/monitor?" <> URI.encode_query(query), true)}
  end

  def handle_event("refresh_usage", _params, socket) do
    %{state: %{user: user} = state, current_user: current_user} = socket.assigns

    if user do
      push_state(socket, read_usage(state, current_user))
    else
      Logger.warning("#{@log} Refresh usage pressed for a client not created yet")
      {:noreply, socket}
    end
  end

  def handle_event("reset_usage", _params, socket) do
    %{state: %{user: user, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    cond do
      user == nil or user.usage_plan_id == nil ->
        Logger.warning("#{@log} Reset usage pressed for a client without a usage plan")
        {:noreply, socket}

      not ClientUsage.can_reset?(current_user, tenant_id) ->
        Logger.warning(
          "#{@log} Refused to reset the usage of client #{user.id} in tenant #{tenant_id}: not a tenant admin"
        )

        push_state(socket, state, [
          {:notify, :error, "Only a tenant admin may reset a client's usage"}
        ])

      true ->
        case ClientUsage.reset(tenant_id, ClientUsage.user_key(user.id)) do
          :ok ->
            push_state(socket, Map.merge(state, plan_usage(tenant_id, user, current_user)), [
              {:notify, :success, "Usage of #{user.display_name} reset"}
            ])

          {:error, message} ->
            push_state(socket, state, [{:notify, :error, message}])
        end
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} Ignoring #{inspect(event)} (#{inspect(params)}): the client tab does not offer it"
    )

    {:noreply, socket}
  end

  # The tab's next state, and what the Workbench does with it.
  defp push_state(socket, state, effects \\ []) do
    send(self(), {:client_item, socket.assigns.key, state, effects})
    {:noreply, assign(socket, :state, state)}
  end

  # ---- Save ----

  defp save(socket) do
    %{state: state, current_user: current_user} = socket.assigns
    form = state.form
    methods = ClientForm.parse_auth_methods(form)

    attrs =
      Map.merge(
        %{
          display_name: String.trim(form["display_name"] || ""),
          auth_methods: methods,
          auth_match: ClientForm.parse_auth_match(form["auth_match"]),
          test_control_headers: ClientForm.parse_test_control_headers(form)
        },
        ClientForm.changes(form, state.can_grant_pipelines, state.usage_plans)
      )

    if methods == [] do
      push_state(socket, %{state | error: "Turn on at least one sign-in method"})
    else
      case write_user(state, attrs, current_user) do
        {:ok, record} ->
          saved(socket, state, record, current_user)

        {:error, error} ->
          Logger.error(
            "#{@log} Failed to save client #{inspect(state.user && state.user.id)} in " <>
              "tenant #{state.tenant_id}: #{inspect(error)}"
          )

          push_state(socket, %{state | error: ClientForm.format_errors(error)})
      end
    end
  end

  defp write_user(%{user: nil, tenant_id: tenant_id}, attrs, current_user) do
    attrs
    |> Map.merge(%{tenant_id: tenant_id, active: true})
    |> Client.create(actor: current_user, tenant: tenant_id)
  end

  defp write_user(%{user: user, tenant_id: tenant_id}, attrs, current_user),
    do: Client.update(user, attrs, actor: current_user, tenant: tenant_id)

  # The client is written: its certificates and pins follow, then the editor
  # reads it again. A password the write made (Password on for the first
  # time) is shown once.
  defp saved(socket, state, record, current_user) do
    %{tenant_id: tenant_id, form: form} = state
    new? = is_nil(state.user)

    selected =
      if :client_cert in record.auth_methods, do: ClientForm.selected_cert_ids(form), else: []

    ClientForm.apply_certificate_selection(
      state.certificates,
      selected,
      record.id,
      tenant_id,
      current_user
    )

    pin_errors = save_pins(state, record.id, current_user)
    ClientForm.broadcast_changed(tenant_id)

    fresh = new_state(tenant_id, record_or_read(record, tenant_id, current_user), current_user)

    fresh =
      case record.__metadata__[:plaintext_password] do
        nil -> fresh
        _password -> reveal(fresh, record, "Password")
      end

    effects =
      [{:notify, :success, if(new?, do: "Client created", else: "Client saved")}] ++
        Enum.map(pin_errors, &{:notify, :error, &1}) ++
        if(new?, do: [{:rekey, key(fresh)}], else: [])

    push_state(socket, fresh, effects)
  end

  # The client as `get_client/3` reads it, for every field the editor
  # shows; the written record if that read fails.
  defp record_or_read(record, tenant_id, current_user) do
    case ClientForm.get_client(record.id, tenant_id, current_user) do
      {:ok, user} ->
        user

      {:error, error} ->
        Logger.error("#{@log} Could not read client #{record.id} again: #{inspect(error)}")
        record
    end
  end

  # The pins the form changed, each written on its own (pinning is licensed,
  # clearing is not): the messages of those that failed.
  defp save_pins(state, user_id, current_user) do
    changed =
      for {type, _label, _attr} <- @pin_types,
          name = "#{type}_version",
          state.form[name] != state.saved_form[name],
          do: {type, state.form[name]}

    if changed == [] do
      []
    else
      case ClientForm.get_client(user_id, state.tenant_id, current_user) do
        {:ok, user} ->
          for {type, value} <- changed,
              result =
                ClientForm.pin_version(
                  user,
                  type,
                  ClientForm.parse_version(value),
                  state.tenant_id,
                  current_user
                ),
              result != :ok do
            case result do
              {:error, :unlicensed} ->
                "Per-client #{type} versions are not covered by the licence"

              {:error, _error} ->
                "Failed to set the #{type} version"
            end
          end

        {:error, error} ->
          Logger.error("#{@log} Could not read client #{user_id} to pin: #{inspect(error)}")
          ["Failed to set the version pins"]
      end
    end
  end

  defp refresh_user(state, current_user) do
    case ClientForm.get_client(state.user.id, state.tenant_id, current_user) do
      {:ok, user} ->
        %{state | user: user}

      {:error, error} ->
        Logger.error("#{@log} Could not read client #{state.user.id} again: #{inspect(error)}")

        state
    end
  end

  defp reveal(state, record, label) do
    %{
      state
      | reveal: %{
          label: label,
          username: record.username,
          password: record.__metadata__[:plaintext_password]
        },
        show_password: false
    }
  end

  # ---- Render ----------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assigns
      |> assign(:sections, sections(assigns.state))
      |> assign(:methods, ClientForm.parse_auth_methods(assigns.state.form))

    ~H"""
    <div id={Workbench.item_dom_id(@key, @pane)} data-workbench-item={@key} class="text-sm">
      <div class="flex flex-wrap items-center gap-x-4 gap-y-2 pb-4 border-b border-gray-200 dark:border-gray-700">
        <form
          id={@dom_prefix <> "name-form"}
          phx-change="change"
          phx-submit="save"
          phx-target={@myself}
          class="flex-1 min-w-[14rem]"
        >
          <label for={@dom_prefix <> "display-name"} class="sr-only">Display name</label>
          <input
            type="text"
            id={@dom_prefix <> "display-name"}
            name="user[display_name]"
            value={@state.form["display_name"]}
            placeholder="Name shown in logs, like Billing service"
            autocomplete="off"
            phx-debounce="300"
            class="alternera-input text-base font-medium w-full"
          />
        </form>
        <div :if={@state.user} class="flex items-center gap-2 min-w-0">
          <code
            id={@dom_prefix <> "username"}
            class="font-mono text-xs text-gray-600 dark:text-gray-300 break-all"
          >
            {@state.user.username}
          </code>
          <.copy_button
            id={@dom_prefix <> "copy-username"}
            text={@state.user.username}
            title="Copy username"
            size={:sm}
          />
        </div>
        <div :if={@state.user} class="flex items-center gap-2">
          <span class="text-sm text-gray-700 dark:text-gray-300">
            {if @state.user.active, do: "Active", else: "Inactive"}
          </span>
          <.switch_button
            id={@dom_prefix <> "active"}
            checked={@state.user.active}
            aria-label="Active"
            phx-click="toggle_active"
            phx-target={@myself}
          />
        </div>
        <.help_link topic={:clients} />
      </div>

      <.callout :if={@state.error} id={@dom_prefix <> "error"} kind={:error} size={:sm} class="mt-4">
        {@state.error}
      </.callout>

      <.reveal :if={@state.reveal} state={@state} prefix={@dom_prefix} myself={@myself} />

      <div class="mt-4 grid gap-6 sm:grid-cols-[9rem_minmax(0,1fr)]">
        <.section_jump>
          <:item
            :for={{id, label} <- @sections}
            id={@dom_prefix <> "nav-" <> id}
            to={"#" <> @dom_prefix <> id}
            danger={id == "delete"}
          >
            {label}
          </:item>
        </.section_jump>

        <div class="min-w-0 divide-y divide-gray-200 dark:divide-gray-700">
          <.sign_in_section
            state={@state}
            methods={@methods}
            prefix={@dom_prefix}
            myself={@myself}
            current_user={@current_user}
          />
          <.access_section state={@state} prefix={@dom_prefix} myself={@myself} />
          <.permissions_section state={@state} prefix={@dom_prefix} myself={@myself} />
          <.environment_section
            :if={@state.environments != []}
            state={@state}
            prefix={@dom_prefix}
            myself={@myself}
          />
          <.overrides_section
            :if={overrides?(@state)}
            state={@state}
            prefix={@dom_prefix}
            myself={@myself}
          />
          <.usage_section :if={@state.user} state={@state} prefix={@dom_prefix} myself={@myself} />
          <section
            :if={@state.user}
            id={@dom_prefix <> "delete"}
            class="py-5 flex flex-wrap items-center gap-3"
          >
            <div class="flex-1 min-w-[14rem]">
              <h3 class="text-sm font-medium text-red-700 dark:text-red-300">Delete</h3>
              <p class="text-xs text-gray-500 dark:text-gray-300 mt-0.5">
                Removes the client with its keys, token subjects and IP addresses, and releases its
                certificates. Recorded traffic stays.
              </p>
            </div>
            <button
              type="button"
              id={@dom_prefix <> "delete-button"}
              phx-click="delete"
              phx-target={@myself}
              data-confirm={"Delete #{@state.user.display_name}? This cannot be undone."}
              class="alternera-btn alternera-btn-danger-outline alternera-btn-sm"
            >
              Delete client
            </button>
          </section>
        </div>
      </div>
    </div>
    """
  end

  # The sections the editor shows, for the list beside them.
  defp sections(state) do
    Enum.filter(@sections, fn
      {"environment", _label} -> state.environments != []
      {"overrides", _label} -> overrides?(state)
      {id, _label} when id in ["usage", "delete"] -> state.user != nil
      _section -> true
    end)
  end

  defp overrides?(state) do
    versions = state.versions

    if state.licences.compiled_versions do
      Enum.any?(versions.available_versions, fn {_type, list} -> list != [] end)
    else
      state.user != nil and ClientForm.lapsed_version_pins(state.user, false) != []
    end
  end

  # ---- Revealed once ----

  attr :state, :map, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true

  defp reveal(assigns) do
    ~H"""
    <div
      id={@prefix <> "reveal"}
      class="mt-4 p-4 bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-emerald-500 rounded-lg"
    >
      <div class="flex items-start gap-3">
        <div class="flex-1 min-w-0 space-y-2">
          <p class="text-sm font-medium text-emerald-700 dark:text-emerald-400">
            Copy the password now. It won't be shown again.
          </p>
          <.alternera_detail_list layout="inline" size="xs">
            <:item label="Username">
              <code class="font-mono break-all">{@state.reveal.username}</code>
            </:item>
            <:item label={@state.reveal.label}>
              <span class="inline-flex items-center gap-2">
                <code id={@prefix <> "password"} class="font-mono break-all">
                  {if @state.show_password, do: @state.reveal.password, else: "••••••••••••••••"}
                </code>
                <button
                  type="button"
                  id={@prefix <> "toggle-password"}
                  phx-click="toggle_password"
                  phx-target={@myself}
                  aria-label={if @state.show_password, do: "Hide password", else: "Show password"}
                  class="alternera-icon-btn"
                >
                  <.icon
                    name={if @state.show_password, do: "hero-eye-slash", else: "hero-eye"}
                    class="w-4 h-4"
                  />
                </button>
                <.copy_button
                  id={@prefix <> "copy-password"}
                  text={@state.reveal.password}
                  title="Copy password"
                  size={:sm}
                />
              </span>
            </:item>
          </.alternera_detail_list>
        </div>
        <button
          type="button"
          id={@prefix <> "dismiss-reveal"}
          phx-click="dismiss_reveal"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
        >
          I have copied it
        </button>
      </div>
    </div>
    """
  end

  # ---- Sign-in ----

  attr :state, :map, required: true
  attr :methods, :list, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true
  attr :current_user, :any, required: true

  defp sign_in_section(assigns) do
    rows =
      for {key, method, label, _where} <- ClientForm.method_rows(), do: {key, method, label}

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <section id={@prefix <> "sign-in"} class="pb-5">
      <div class="flex flex-wrap items-center gap-3 mb-1">
        <h3 class="text-sm font-medium text-gray-900 dark:text-white">Sign-in</h3>
        <div class="ml-auto flex items-center gap-2">
          <span class="text-xs text-gray-500 dark:text-gray-300">Accept</span>
          <div
            id={@prefix <> "auth-match"}
            class="alternera-segmented"
            role="radiogroup"
            aria-label="How the sign-in methods combine"
          >
            <button
              :for={{value, label} <- [{"any", "Any method"}, {"all", "All methods"}]}
              type="button"
              role="radio"
              id={@prefix <> "auth-match-" <> value}
              aria-checked={to_string(match_value(@state.form) == value)}
              phx-click="set_auth_match"
              phx-value-match={value}
              phx-target={@myself}
              class="alternera-segment px-3"
            >
              {label}
            </button>
          </div>
        </div>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300 mb-2">
        {if match_value(@state.form) == "all",
          do: "Each door asks for every method on here that it checks.",
          else: "One method on here that the door checks is enough."}
        <span :if={:client_cert in @methods and match_value(@state.form) == "all"}>
          With a certificate required, this client connects over TLS only.
        </span>
      </p>

      <div
        :for={{key, method, label} <- @rows}
        class="border-t border-gray-100 dark:border-gray-700/60"
      >
        <form
          id={@prefix <> "method-" <> key}
          phx-change="change"
          phx-submit="save"
          phx-target={@myself}
          class="flex items-center gap-3 py-2.5"
        >
          <.enabled_switch
            id={@prefix <> key}
            name={"user[#{key}]"}
            checked={@state.form[key] == "true"}
          >
            <span class="text-sm font-medium text-gray-900 dark:text-white">{label}</span>
          </.enabled_switch>
          <span class="text-xs text-gray-500 dark:text-gray-300 truncate">
            {method_summary(@state, method)}
          </span>
        </form>
        <div :if={panel?(@state, method)} class="ml-10 pb-3 space-y-2">
          <.method_panel
            state={@state}
            method={method}
            prefix={@prefix}
            myself={@myself}
            current_user={@current_user}
          />
        </div>
      </div>
    </section>
    """
  end

  defp match_value(form), do: if(form["auth_match"] == "all", do: "all", else: "any")

  defp has_credentials?(state, :api_key), do: state.api_keys != []
  defp has_credentials?(state, :jwt), do: state.jwt_subjects != []
  defp has_credentials?(state, :ip), do: state.ip_addresses != []
  defp has_credentials?(_state, _method), do: false

  # A method's panel shows while it is on, and while the client still holds
  # credentials of a method that is off, so they can be removed.
  defp panel?(state, method) do
    on? = state.form[method_key(method)] == "true"
    on? or has_credentials?(state, method)
  end

  defp method_key(method) do
    Enum.find_value(ClientForm.method_rows(), fn {key, m, _label, _where} ->
      if m == method, do: key
    end)
  end

  # The line beside a method: where it signs in, or what it holds.
  defp method_summary(state, :api_key) when state.api_keys != [],
    do:
      "#{length(state.api_keys)} #{plural(length(state.api_keys), "key", "keys")} · " <>
        @method_hints.api_key

  defp method_summary(state, :jwt) when state.jwt_subjects != [],
    do:
      "#{length(state.jwt_subjects)} #{plural(length(state.jwt_subjects), "subject", "subjects")} · " <>
        @method_hints.jwt

  defp method_summary(state, :ip) when state.ip_addresses != [],
    do:
      "#{length(state.ip_addresses)} #{plural(length(state.ip_addresses), "address", "addresses")} · " <>
        @method_hints.ip

  defp method_summary(_state, method), do: Map.fetch!(@method_hints, method)

  defp plural(1, one, _many), do: one
  defp plural(_count, _one, many), do: many

  attr :state, :map, required: true
  attr :method, :atom, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true
  attr :current_user, :any, required: true

  defp method_panel(%{method: :password} = assigns) do
    ~H"""
    <%= if @state.user && :password in @state.user.auth_methods do %>
      <div class="flex flex-wrap items-center gap-3">
        <span class="text-xs text-gray-500 dark:text-gray-300">
          The password is shown once, when it is made.
        </span>
        <button
          type="button"
          id={@prefix <> "regenerate-password"}
          phx-click="regenerate_password"
          phx-target={@myself}
          data-confirm={"Make a new password for #{@state.user.display_name}? It replaces the current one."}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Regenerate
        </button>
      </div>
    <% else %>
      <p class="text-xs text-gray-500 dark:text-gray-300">A password is made when you save.</p>
    <% end %>
    """
  end

  defp method_panel(%{method: :client_cert} = assigns) do
    ~H"""
    <%= cond do %>
      <% not @state.licences.secure_ingress -> %>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Licensing does not cover access certificates, so none can be assigned here.
        </p>
      <% @state.certificates == [] -> %>
        <p id={@prefix <> "no-certificates"} class="text-xs text-amber-700 dark:text-amber-300">
          No certificate is free to assign. Register or generate one under Access Certificates
          on the Clients tab.
        </p>
      <% true -> %>
        <form
          id={@prefix <> "certificates"}
          phx-change="change"
          phx-submit="save"
          phx-target={@myself}
          class="space-y-1.5"
        >
          <input type="hidden" name="user[cert_ids][]" value="" />
          <label :for={cert <- @state.certificates} class="flex items-center gap-2">
            <input
              type="checkbox"
              id={@prefix <> "cert-" <> cert.id}
              name="user[cert_ids][]"
              value={cert.id}
              checked={cert.id in (@state.form["cert_ids"] || [])}
              class="alternera-check"
            />
            <span class="text-sm text-gray-700 dark:text-gray-300">{cert.name}</span>
            <span :if={cert.not_after} class="text-xs text-gray-500 dark:text-gray-300">
              expires {Calendar.strftime(cert.not_after, "%Y-%m-%d")}
            </span>
          </label>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Free certificates and this client's own. Unticking one releases it; it is not deleted.
          </p>
        </form>
    <% end %>
    """
  end

  defp method_panel(%{method: :api_key} = assigns) do
    ~H"""
    <%= if @state.user do %>
      <div :if={@state.new_api_key} id={@prefix <> "new-api-key"} class="space-y-2">
        <.callout id={@prefix <> "new-api-key-warning"} kind={:warning} size={:sm}>
          <:title>Copy the key "{@state.new_api_key.name}" now</:title>
          It won't be shown again. Only a hash of it is stored.
        </.callout>
        <.code_block
          id={@prefix <> "new-api-key-value"}
          title="Copy API key"
          label="API key"
          phx-no-format
        >{@state.new_api_key.key}</.code_block>
        <button
          type="button"
          id={@prefix <> "dismiss-api-key"}
          phx-click="dismiss_api_key"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          I have copied it
        </button>
      </div>
      <ul :if={@state.api_keys != []} class="space-y-1">
        <li
          :for={key <- @state.api_keys}
          id={@prefix <> "api-key-" <> key.id}
          class="flex flex-wrap items-center gap-x-2 gap-y-1"
        >
          <span class="text-sm text-gray-900 dark:text-white break-all">{key.name}</span>
          <code class="font-mono text-xs text-gray-500 dark:text-gray-300 break-all">{ClientForm.key_hint(
            key
          )}</code>
          <.alternera_badge :if={ClientApiKey.existing?(key)} color="gray" variant="small">
            Existing ID and secret
          </.alternera_badge>
          <.credential_state
            id={@prefix <> "api-key-state-" <> key.id}
            active={key.active}
            expired={ClientForm.api_key_expired?(key)}
          />
          <span class="text-xs text-gray-500 dark:text-gray-300">
            expires {ClientForm.format_datetime(key.expires_at)}
          </span>
          <span class="ml-auto flex items-center gap-1">
            <.row_switch
              id={@prefix <> "toggle-api-key-" <> key.id}
              active={key.active}
              event="toggle_api_key"
              value={key.id}
              myself={@myself}
            />
            <.row_delete
              id={@prefix <> "delete-api-key-" <> key.id}
              event="delete_api_key"
              value={key.id}
              confirm="Delete this API key? Clients using it can no longer sign in."
              myself={@myself}
            />
          </span>
        </li>
      </ul>
      <form
        id={@prefix <> "create-api-key"}
        phx-submit="create_api_key"
        phx-change="api_key_form"
        phx-target={@myself}
        class="flex flex-wrap items-center gap-2"
      >
        <input
          type="text"
          id={@prefix <> "api-key-name"}
          name="api_key[name]"
          value={@state.api_key_form["name"]}
          required
          maxlength="100"
          autocomplete="off"
          placeholder="New key's name"
          aria-label="New key's name"
          class={[
            "alternera-input-sm flex-1 min-w-[10rem]",
            @state.api_key_error && "alternera-input-error"
          ]}
        />
        <input
          type="date"
          id={@prefix <> "api-key-expires"}
          name="api_key[expires_on]"
          value={@state.api_key_form["expires_on"]}
          aria-label="Expires at the end of (UTC), optional"
          title="Expires at the end of this day (UTC). Empty: never."
          class="alternera-input-sm"
        />
        <button
          type="submit"
          id={@prefix <> "create-api-key-button"}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
        >
          New key
        </button>
      </form>
      <p
        :if={@state.api_key_error}
        id={@prefix <> "api-key-error"}
        class="text-xs text-red-700 dark:text-red-300"
      >
        {@state.api_key_error}
      </p>
      <form
        id={@prefix <> "add-client-secret"}
        phx-submit="add_client_secret"
        phx-change="client_secret_form"
        phx-target={@myself}
        class="space-y-2 pt-1"
      >
        <h4 class="text-xs font-medium text-gray-700 dark:text-gray-300">
          Add a client ID and secret it already uses
        </h4>
        <div class="flex flex-wrap items-center gap-2">
          <input
            type="text"
            id={@prefix <> "client-secret-name"}
            name="client_secret[name]"
            value={@state.client_secret_form["name"]}
            required
            maxlength="100"
            autocomplete="off"
            placeholder="Name"
            aria-label="Name of the client ID and secret"
            class="alternera-input-sm flex-1 min-w-[8rem]"
          />
          <input
            type="text"
            id={@prefix <> "client-secret-id"}
            name="client_secret[existing_id]"
            value={@state.client_secret_form["existing_id"]}
            required
            maxlength="255"
            autocomplete="off"
            placeholder="Client ID"
            aria-label="Client ID"
            class="alternera-input-sm flex-1 min-w-[10rem] font-mono"
          />
          <%!-- Typed text stays in the browser until Add: the server never
               renders it back, so a patch must not blank it. A new id after
               a pair is added gives an empty field. --%>
          <div
            id={@prefix <> "client-secret-field-#{@state.user.id}-#{@state.client_secret_round}"}
            phx-update="ignore"
            class="flex-1 min-w-[10rem]"
          >
            <input
              type="password"
              id={@prefix <> "client-secret-secret-#{@state.user.id}-#{@state.client_secret_round}"}
              name="client_secret[secret]"
              required
              minlength={ClientApiKey.min_secret_length()}
              maxlength="500"
              autocomplete="new-password"
              placeholder="Client secret"
              aria-label="Client secret"
              class="alternera-input-sm w-full font-mono"
            />
          </div>
          <input
            type="date"
            id={@prefix <> "client-secret-expires"}
            name="client_secret[expires_on]"
            value={@state.client_secret_form["expires_on"]}
            aria-label="Expires at the end of (UTC), optional"
            title="Expires at the end of this day (UTC). Empty: never."
            class="alternera-input-sm"
          />
          <button
            type="submit"
            id={@prefix <> "add-client-secret-button"}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            Add
          </button>
        </div>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          For sites that accept Existing client ID and secret. Only a hash is stored, and the secret can't be shown again.
        </p>
        <p
          :if={@state.client_secret_error}
          id={@prefix <> "client-secret-error"}
          class="text-xs text-red-700 dark:text-red-300"
        >
          {@state.client_secret_error}
        </p>
      </form>
      <div :if={@state.key_log != []} id={@prefix <> "key-log"} class="space-y-1 pt-1">
        <h4 class="text-xs font-medium text-gray-700 dark:text-gray-300">
          What happened with the keys
        </h4>
        <ul class="space-y-1">
          <li
            :for={entry <- @state.key_log}
            class="text-xs text-gray-700 dark:text-gray-300 break-words"
          >
            <span class="text-gray-500 dark:text-gray-400">{ClientForm.format_datetime(entry.at)}</span>
            {GuestClient.log_line(entry, @current_user)}
          </li>
        </ul>
      </div>
    <% else %>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Keys can be made once the client is created.
      </p>
    <% end %>
    """
  end

  defp method_panel(%{method: :jwt} = assigns) do
    ~H"""
    <%= if @state.user do %>
      <ul :if={@state.jwt_subjects != []} class="space-y-1">
        <li
          :for={subject <- @state.jwt_subjects}
          id={@prefix <> "jwt-subject-" <> subject.id}
          class="flex items-center gap-2"
        >
          <span class="text-sm text-gray-900 dark:text-white">
            {if subject.trusted_issuer, do: subject.trusted_issuer.name, else: "Unknown issuer"}
          </span>
          <code class="font-mono text-xs text-gray-500 dark:text-gray-300 break-all">
            {subject.subject}
          </code>
          <span class="ml-auto">
            <.row_delete
              id={@prefix <> "delete-jwt-subject-" <> subject.id}
              event="delete_jwt_subject"
              value={subject.id}
              confirm="Remove this token subject? Tokens naming it no longer sign this client in."
              myself={@myself}
            />
          </span>
        </li>
      </ul>
      <%= cond do %>
        <% @state.issuers == [] -> %>
          <p id={@prefix <> "no-issuers"} class="text-xs text-gray-500 dark:text-gray-300">
            This tenant trusts no issuer yet. Add one under Trusted issuers on the Reverse Sites tab.
          </p>
        <% true -> %>
          <form
            id={@prefix <> "create-jwt-subject"}
            phx-submit="create_jwt_subject"
            phx-change="jwt_subject_form"
            phx-target={@myself}
            class="flex flex-wrap items-center gap-2"
          >
            <select
              id={@prefix <> "jwt-issuer"}
              name="jwt_subject[trusted_issuer_id]"
              required
              aria-label="Issuer"
              class="alternera-input-sm w-48"
            >
              <option value="" selected={@state.jwt_subject_form["trusted_issuer_id"] in [nil, ""]}>
                Pick an issuer
              </option>
              <option
                :for={issuer <- @state.issuers}
                value={issuer.id}
                selected={@state.jwt_subject_form["trusted_issuer_id"] == issuer.id}
              >
                {issuer.name}{if issuer.active, do: "", else: " (off)"}
              </option>
            </select>
            <input
              type="text"
              id={@prefix <> "jwt-subject"}
              name="jwt_subject[subject]"
              value={@state.jwt_subject_form["subject"]}
              required
              maxlength="500"
              autocomplete="off"
              placeholder="Subject, like billing-service"
              aria-label="Subject"
              class={[
                "alternera-input-sm flex-1 min-w-[10rem] font-mono",
                @state.jwt_subject_error && "alternera-input-error"
              ]}
            />
            <button
              type="submit"
              id={@prefix <> "create-jwt-subject-button"}
              class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            >
              Add subject
            </button>
          </form>
      <% end %>
      <p
        :if={@state.jwt_subject_error}
        id={@prefix <> "jwt-subject-error"}
        class="text-xs text-red-700 dark:text-red-300"
      >
        {@state.jwt_subject_error}
      </p>
    <% else %>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Subjects can be added once the client is created.
      </p>
    <% end %>
    """
  end

  defp method_panel(%{method: :ip} = assigns) do
    ~H"""
    <%= if @state.user do %>
      <p
        :if={@state.ip_addresses == [] and @state.form["method_ip"] == "true"}
        id={@prefix <> "no-ip"}
        class="text-xs text-amber-700 dark:text-amber-300"
      >
        No address yet: this method signs nobody in until one is added.
      </p>
      <ul :if={@state.ip_addresses != []} class="space-y-1">
        <li
          :for={ip <- @state.ip_addresses}
          id={@prefix <> "ip-" <> ip.id}
          data-palette-scope={ip.ip_address}
          class="flex flex-wrap items-center gap-x-2 gap-y-1"
        >
          <code class="font-mono text-sm text-gray-900 dark:text-white break-all">{ip.ip_address}</code>
          <.credential_state id={@prefix <> "ip-state-" <> ip.id} active={ip.active} expired={false} />
          <span :if={ip.description} class="text-xs text-gray-500 dark:text-gray-300">
            {ip.description}
          </span>
          <span class="text-xs text-gray-500 dark:text-gray-300">
            {ip.total_requests || 0} requests · 24h
          </span>
          <span class="ml-auto flex items-center gap-1">
            <.row_switch
              id={@prefix <> "toggle-ip-" <> ip.id}
              active={ip.active}
              event="toggle_ip"
              value={ip.id}
              myself={@myself}
            />
            <.row_delete
              id={@prefix <> "delete-ip-" <> ip.id}
              event="delete_ip"
              value={ip.id}
              confirm="Delete this IP address?"
              myself={@myself}
            />
          </span>
        </li>
      </ul>
      <%= if @state.can_claim_ip do %>
        <form
          id={@prefix <> "add-ip"}
          phx-submit="add_ip"
          phx-target={@myself}
          class="flex flex-wrap items-center gap-2"
        >
          <input
            type="text"
            id={@prefix <> "ip-address"}
            name="ip"
            placeholder="IP address, like 192.168.1.100"
            aria-label="IP address"
            autocomplete="off"
            class={[
              "alternera-input-sm flex-1 min-w-[10rem] font-mono",
              @state.ip_error && "alternera-input-error"
            ]}
          />
          <input
            type="text"
            id={@prefix <> "ip-description"}
            name="description"
            placeholder="Description (optional)"
            aria-label="Description"
            autocomplete="off"
            class="alternera-input-sm flex-1 min-w-[10rem]"
          />
          <button
            type="submit"
            id={@prefix <> "add-ip-button"}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            Add address
          </button>
        </form>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          At most 10 per client; an address belongs to one client only.
        </p>
      <% else %>
        <p id={@prefix <> "ip-claim-restricted"} class="text-xs text-gray-500 dark:text-gray-300">
          {ClientForm.ip_claim_refused_message()}
        </p>
      <% end %>
      <p
        :if={@state.ip_error}
        id={@prefix <> "ip-error"}
        class="text-xs text-red-700 dark:text-red-300"
      >
        {@state.ip_error}
      </p>
    <% else %>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Addresses can be added once the client is created.
      </p>
    <% end %>
    """
  end

  attr :id, :string, required: true
  attr :active, :boolean, required: true
  attr :expired, :boolean, required: true

  defp credential_state(assigns) do
    ~H"""
    <%= cond do %>
      <% not @active -> %>
        <.alternera_badge id={@id} color="gray" variant="small">Off</.alternera_badge>
      <% @expired -> %>
        <.alternera_badge id={@id} color="orange" variant="small">Expired</.alternera_badge>
      <% true -> %>
        <.alternera_badge id={@id} color="green" variant="small">Active</.alternera_badge>
    <% end %>
    """
  end

  attr :id, :string, required: true
  attr :active, :boolean, required: true
  attr :event, :string, required: true
  attr :value, :string, required: true
  attr :myself, :any, required: true

  defp row_switch(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click={@event}
      phx-value-id={@value}
      phx-target={@myself}
      title={if @active, do: "Turn off", else: "Turn on"}
      aria-label={if @active, do: "Turn off", else: "Turn on"}
      class="alternera-icon-btn"
    >
      <.icon name={if @active, do: "hero-pause", else: "hero-play"} class="w-4 h-4" />
    </button>
    """
  end

  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :value, :string, required: true
  attr :confirm, :string, required: true
  attr :myself, :any, required: true

  defp row_delete(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click={@event}
      phx-value-id={@value}
      phx-target={@myself}
      data-confirm={@confirm}
      title="Delete"
      aria-label="Delete"
      class="alternera-icon-btn text-red-600 dark:text-red-400"
    >
      <.icon name="hero-trash" class="w-4 h-4" />
    </button>
    """
  end

  # ---- Access ----

  attr :state, :map, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true

  defp access_section(assigns) do
    assigns =
      assign(
        assigns,
        :selected_sites,
        ClientForm.selected_reverse_site_ids(assigns.state.form)
      )

    ~H"""
    <section id={@prefix <> "access"} class="py-5">
      <h3 class="text-sm font-medium text-gray-900 dark:text-white mb-3">Access</h3>
      <form
        id={@prefix <> "access-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="grid gap-x-4 gap-y-3 sm:grid-cols-[8rem_minmax(0,1fr)] sm:items-start"
      >
        <label
          for={@prefix <> "allowed-networks"}
          class="text-sm text-gray-600 dark:text-gray-300 sm:pt-1.5"
        >
          Only from
        </label>
        <div>
          <input
            type="text"
            id={@prefix <> "allowed-networks"}
            name="user[allowed_networks]"
            value={@state.form["allowed_networks"]}
            placeholder="Anywhere"
            autocomplete="off"
            phx-debounce="300"
            class="alternera-input-sm w-full font-mono"
          />
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Addresses or CIDR blocks; a request from elsewhere is refused: 403 at a reverse site, 407 on the forward proxy port.
          </p>
        </div>

        <span class="text-sm text-gray-600 dark:text-gray-300 sm:pt-0.5">Reverse sites</span>
        <div>
          <.enabled_switch
            id={@prefix <> "all-reverse-sites"}
            name="user[all_reverse_sites]"
            checked={@state.form["all_reverse_sites"] == "true"}
          >
            All reverse sites
          </.enabled_switch>
          <input type="hidden" name="user[reverse_site_ids][]" value="" />
          <div
            id={@prefix <> "reverse-site-list"}
            class={["mt-2 space-y-1", @state.form["all_reverse_sites"] == "true" && "hidden"]}
          >
            <p :if={@state.reverse_sites == []} class="text-xs text-gray-500 dark:text-gray-300">
              This tenant has no reverse sites yet.
            </p>
            <label :for={site <- @state.reverse_sites} class="flex items-center gap-2">
              <input
                type="checkbox"
                id={@prefix <> "reverse-site-" <> site.id}
                name="user[reverse_site_ids][]"
                value={site.id}
                checked={site.id in @selected_sites}
                class="alternera-check"
              />
              <span class="text-sm text-gray-700 dark:text-gray-300">{site.name}</span>
            </label>
          </div>
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Where this client's API keys and tokens sign in.
          </p>
        </div>

        <label for={@prefix <> "groups"} class="text-sm text-gray-600 dark:text-gray-300 sm:pt-1.5">
          Groups
        </label>
        <div>
          <input
            type="text"
            id={@prefix <> "groups"}
            name="user[groups]"
            value={@state.form["groups"]}
            placeholder="None"
            autocomplete="off"
            phx-debounce="300"
            class="alternera-input-sm w-full font-mono"
          />
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Comma-separated, for a pipeline's Client group condition.
          </p>
        </div>

        <label
          for={@prefix <> "token-scopes"}
          class="text-sm text-gray-600 dark:text-gray-300 sm:pt-1.5"
        >
          Token scopes
        </label>
        <div>
          <input
            type="text"
            id={@prefix <> "token-scopes"}
            name="user[token_scopes]"
            value={@state.form["token_scopes"]}
            placeholder="None"
            autocomplete="off"
            phx-debounce="300"
            class="alternera-input-sm w-full font-mono"
          />
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            What the token endpoint may grant, separated by spaces.
          </p>
        </div>
      </form>
    </section>
    """
  end

  # ---- Permissions ----

  attr :state, :map, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true

  defp permissions_section(assigns) do
    assigns =
      assign(
        assigns,
        :relay?,
        ClientForm.relay_client_address_offered?(
          assigns.state.licences.secure_relay,
          assigns.state.user
        )
      )

    ~H"""
    <section id={@prefix <> "permissions"} class="py-5">
      <h3 class="text-sm font-medium text-gray-900 dark:text-white mb-2">Permissions</h3>
      <form
        id={@prefix <> "permissions-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="space-y-3"
      >
        <.permission
          :if={@state.can_grant_pipelines}
          id={@prefix <> "pipelines-may-act-as"}
          name="pipelines_may_act_as"
          form={@state.form}
          label="Pipelines may act as this client"
          hint="A pipeline's Request step may call the forward side as this client."
        />
        <.permission
          id={@prefix <> "test-control-headers"}
          name="test_control_headers"
          form={@state.form}
          label="Test-control headers"
          hint="Its requests may create, change and delete tests with the ALTERNERA-TEST-* headers."
        />
        <.permission
          :if={@relay?}
          id={@prefix <> "relay-client-address"}
          name="relay_client_address"
          form={@state.form}
          label="Relay client address"
          hint={
            if @state.licences.secure_relay,
              do: "The companion relay connecting as this client may say which client it carries.",
              else:
                "Licensing no longer covers the companion relay: this can be switched off, not on."
          }
        />
      </form>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :form, :map, required: true
  attr :label, :string, required: true
  attr :hint, :string, required: true

  defp permission(assigns) do
    ~H"""
    <div>
      <.enabled_switch id={@id} name={"user[#{@name}]"} checked={@form[@name] == "true"}>
        <span class="text-sm text-gray-900 dark:text-white">{@label}</span>
      </.enabled_switch>
      <p id={@id <> "-hint"} class="ml-10 text-xs text-gray-500 dark:text-gray-300">{@hint}</p>
    </div>
    """
  end

  # ---- Environment ----

  attr :state, :map, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true

  # Saved, and with the licence every environment (`EnvironmentTag.stages/2`);
  # `EnvironmentTag.change/1` reads the select at the save.
  defp environment_section(assigns) do
    ~H"""
    <section id={@prefix <> "environment"} class="py-5">
      <h3 class="text-sm font-medium text-gray-900 dark:text-white">Environment</h3>
      <p class="text-xs text-gray-500 dark:text-gray-300 mb-3">
        The environment this client's requests run in, at the forward door and at every reverse
        site. It wins over a reverse site's. Saved runs the pipelines as saved, before a
        release makes them live. None: the site's, or what is live.
      </p>
      <form
        id={@prefix <> "environment-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="flex flex-wrap items-center gap-3"
      >
        <label
          for={@prefix <> "environment-select"}
          class="text-sm text-gray-600 dark:text-gray-300 w-32"
        >
          Environment
        </label>
        <select
          id={@prefix <> "environment-select"}
          name="user[environment_id]"
          class="alternera-input-sm"
        >
          <option value="" selected={@state.form["environment_id"] in [nil, ""]}>None</option>
          <option
            :for={
              {id, name} <-
                EnvironmentTag.select_options(@state.environments, @state.form["environment_id"])
            }
            value={id}
            selected={@state.form["environment_id"] == id}
          >
            {name}
          </option>
        </select>
      </form>
    </section>
    """
  end

  # ---- Overrides ----

  attr :state, :map, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true

  defp overrides_section(assigns) do
    assigns = assign(assigns, :pins, pin_selects(assigns.state))

    ~H"""
    <section id={@prefix <> "overrides"} class="py-5">
      <h3 class="text-sm font-medium text-gray-900 dark:text-white">Overrides</h3>
      <p class="text-xs text-gray-500 dark:text-gray-300 mb-3">
        The compiled version this client's traffic runs. Tenant default unless set.
      </p>
      <.callout
        :if={not @state.licences.compiled_versions}
        id={@prefix <> "lapsed-pins"}
        kind={:warning}
        size={:sm}
        class="mb-3"
      >
        Licensing no longer covers per-client versions. A pin keeps applying until it is cleared.
      </.callout>
      <form
        id={@prefix <> "overrides-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="grid gap-x-4 gap-y-2 sm:grid-cols-[8rem_minmax(0,16rem)] sm:items-center"
      >
        <%= for {type, label, options, default_label} <- @pins do %>
          <label for={@prefix <> "pin-" <> type} class="text-sm text-gray-600 dark:text-gray-300">
            {label}
          </label>
          <select
            id={@prefix <> "pin-" <> type}
            name={"user[#{type}_version]"}
            class="alternera-input-sm"
          >
            <option value="" selected={@state.form["#{type}_version"] == ""}>{default_label}</option>
            <option
              :for={{value, text, disabled?} <- options}
              value={value}
              selected={@state.form["#{type}_version"] == value}
              disabled={disabled?}
            >
              {text}
            </option>
          </select>
        <% end %>
      </form>
    </section>
    """
  end

  # Each type's select: `{type, label, options, default label}`; while
  # licensed the type's versions, else only the pin the client still holds,
  # which can be cleared and not chosen again.
  defp pin_selects(%{licences: %{compiled_versions: true}} = state) do
    versions = state.versions

    for {type, label, _attr} <- @pin_types,
        available = available_versions(versions, type),
        available != [] do
      selected = ClientForm.parse_version(state.form["#{type}_version"] || "")

      options =
        [{"0", "Interpreted", false}] ++
          for(
            v <- ClientForm.version_options(available, selected),
            do: {to_string(v), "v#{v}", false}
          )

      {type, label, options, default_label(versions, type)}
    end
  end

  defp pin_selects(state) do
    for {type, label, version} <- ClientForm.lapsed_version_pins(state.user, false) do
      {type, label, [{to_string(version), ClientForm.pinned_version_label(version), true}],
       "Tenant default (clear the pin)"}
    end
  end

  defp available_versions(versions, type), do: Map.get(versions.available_versions, type, [])

  defp default_label(versions, type),
    do: "Tenant default" <> active_suffix(Map.get(versions.active_versions, type))

  defp active_suffix(nil), do: ""
  defp active_suffix(version), do: " (v#{version})"

  # ---- Usage ----

  attr :state, :map, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true

  defp usage_section(assigns) do
    ~H"""
    <section id={@prefix <> "usage"} class="py-5">
      <div class="flex items-center gap-3 mb-3">
        <h3 class="text-sm font-medium text-gray-900 dark:text-white">Usage</h3>
        <%!-- Read when the tab opens; traffic goes on while it stays open. --%>
        <button
          type="button"
          id={@prefix <> "refresh-usage"}
          phx-click="refresh_usage"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1" /> Refresh
        </button>
        <button
          type="button"
          id={@prefix <> "open-live"}
          phx-click="open_live"
          phx-target={@myself}
          class="ml-auto text-sm text-blue-700 dark:text-blue-300 hover:underline"
        >
          Connections in Live <.icon name="hero-arrow-right" class="w-3.5 h-3.5" />
        </button>
      </div>
      <div class="grid gap-3 grid-cols-2 sm:grid-cols-3">
        <div class="rounded-md bg-gray-50 dark:bg-gray-900/40 px-3 py-2">
          <p class="text-xs text-gray-500 dark:text-gray-300">Requests · 24h</p>
          <p id={@prefix <> "requests"} class="text-lg font-medium text-gray-900 dark:text-white">
            {@state.stats.total_requests}
          </p>
        </div>
        <div class="rounded-md bg-gray-50 dark:bg-gray-900/40 px-3 py-2">
          <p class="text-xs text-gray-500 dark:text-gray-300">Last request (UTC)</p>
          <p
            id={@prefix <> "last-request"}
            class="text-sm font-medium text-gray-900 dark:text-white mt-1"
          >
            {if @state.stats.last_used_at,
              do: Calendar.strftime(@state.stats.last_used_at, "%Y-%m-%d %H:%M"),
              else: "None in 24h"}
          </p>
        </div>
      </div>
      <form
        id={@prefix <> "usage-plan-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="mt-4 flex flex-wrap items-center gap-3"
      >
        <label for={@prefix <> "usage-plan"} class="text-sm text-gray-600 dark:text-gray-300 w-32">
          Usage plan
        </label>
        <select id={@prefix <> "usage-plan"} name="user[usage_plan_id]" class="alternera-input-sm">
          <option value="" selected={@state.form["usage_plan_id"] in [nil, ""]}>No plan</option>
          <option
            :for={
              {id, label} <-
                AlterneraWeb.TenantShow.UsagePlansTab.plan_options(@state.usage_plans)
            }
            value={id}
            selected={@state.form["usage_plan_id"] == id}
          >
            {label}
          </option>
        </select>
      </form>
      <%!-- The saved plan's usage, read when the tab opens and on Refresh (`ClientUsage`). --%>
      <div
        :if={@state.user && @state.user.usage_plan_id}
        class="mt-4 pt-4 border-t border-gray-200 dark:border-gray-700"
      >
        <h4 class="text-sm font-medium text-gray-900 dark:text-white mb-2">Plan usage</h4>
        <ClientUsage.usage_panel
          id={@prefix <> "plan-usage"}
          plan={@state.usage_plan}
          usage={@state.plan_usage}
          site_names={@state.usage_site_names}
          client_ref={ClientUsage.user_key(@state.user.id)}
          can_reset={@state.can_reset_usage}
          reset_event="reset_usage"
          target={@myself}
          confirm={"Reset the usage of #{@state.user.display_name}? Its rate starts with a full burst and this window's quota counts from zero, at every site and the forward proxy port."}
        />
      </div>
    </section>
    """
  end
end
