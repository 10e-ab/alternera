defmodule ReactiveProxyWeb.TenantShow.AuthorizationTab do
  @moduledoc """
  LiveComponent for managing host-bound authorization profiles in the tenant
  page (025 host-bound authorization). Lets tenant admins bind a hostname
  pattern to OAuth2/static-token credentials so probe/replay requests to that
  host are automatically authorized; any tenant member can view the list and
  trigger a manual "Fetch token now".

  License gating: while the `:auth_profiles` licensed feature is off the
  parent hides the tab — unless the tenant still holds profiles. Those rows
  block deleting the tenant, and a move back to the free-tier default is
  never gated, so the tab then renders in a delete-only mode
  (`@licensed == false`): the list and its delete buttons, a notice, and
  nothing else. Reading a profile stays licence-gated for a normal actor, so
  that mode loads its rows unauthorized — and therefore selects only what
  names a profile (no credential field, no `display_*` calculation, no token
  status). The destroy itself always runs as the real actor, so the
  tenant-admin policy decides. Create, edit, enable/disable and "Fetch token
  now" check the gate themselves.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query

  alias ReactiveProxy.Testing.AuthProfile
  alias ReactiveProxy.Testing.AuthTokenCache
  alias ReactiveProxyWeb.Live.Shared.Pagination
  alias ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers

  @oauth2_grant_types ~w(oauth2_client_credentials oauth2_password oauth2_refresh_token)

  @grant_type_options [
    {"oauth2_client_credentials", "OAuth2 Client Credentials"},
    {"oauth2_password", "OAuth2 Password"},
    {"oauth2_refresh_token", "OAuth2 Refresh Token"},
    {"static_token", "Static Token"}
  ]

  @client_auth_method_options [
    {"body", "Send in request body"},
    {"basic_header", "Basic auth header"}
  ]

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_profiles, [])
      |> assign(:profiles, [])
      |> assign(:profiles_page, 1)
      |> assign(:profiles_total_pages, 1)
      |> assign(:profiles_total_count, 0)
      |> assign(:token_statuses, %{})
      |> assign(:show_profile_modal, false)
      |> assign(:editing_profile, nil)
      |> assign(:profile_form, default_profile_form())
      |> assign(:profile_form_error, nil)
      |> assign(:fetching_token_id, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    is_admin = Map.get(assigns, :is_admin, false)

    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:is_admin, is_admin)
      |> assign(:licensed, ReactiveProxy.Licensing.feature_enabled?(:auth_profiles))
      |> assign(:timezone, current_user.timezone || "UTC")

    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> reload_profiles()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("show_create_profile_modal", _params, socket) do
    guard_licensed(socket, fn ->
      socket =
        socket
        |> assign(:show_profile_modal, true)
        |> assign(:editing_profile, nil)
        |> assign(:profile_form, default_profile_form())
        |> assign(:profile_form_error, nil)

      {:noreply, socket}
    end)
  end

  def handle_event("edit_profile", %{"id" => id}, socket) do
    guard_licensed(socket, fn ->
      case find_profile(socket, id) do
        nil ->
          Logger.warning("Auth profile not found for edit: #{id}")
          notify_parent({:error, "Authorization profile not found"})
          {:noreply, socket}

        profile ->
          socket =
            socket
            |> assign(:show_profile_modal, true)
            |> assign(:editing_profile, profile)
            |> assign(:profile_form, profile_to_form(profile, socket.assigns.timezone))
            |> assign(:profile_form_error, nil)

          {:noreply, socket}
      end
    end)
  end

  def handle_event("profiles_page", %{"page" => page}, socket) do
    {:noreply, Pagination.assign_page(socket, :profiles, socket.assigns.all_profiles, page)}
  end

  def handle_event("hide_profile_modal", _params, socket) do
    {:noreply, assign(socket, :show_profile_modal, false)}
  end

  def handle_event("update_profile_form", %{"profile_form" => params}, socket) do
    {:noreply, assign(socket, :profile_form, params)}
  end

  def handle_event("save_profile", %{"profile_form" => params}, socket) do
    guard_licensed(socket, fn ->
      guard_admin(socket, fn ->
        case socket.assigns.editing_profile do
          nil -> create_profile(params, socket)
          profile -> update_profile(profile, params, socket)
        end
      end)
    end)
  end

  def handle_event("toggle_enabled", %{"id" => id}, socket) do
    guard_licensed(socket, fn ->
      guard_admin(socket, fn -> toggle_profile_enabled(id, socket) end)
    end)
  end

  # Not behind `guard_licensed/2`: deleting is the one write that stays open
  # after the licence lapses (see the moduledoc).
  def handle_event("delete_profile", %{"id" => id}, socket) do
    guard_admin(socket, fn -> delete_profile(id, socket) end)
  end

  # Available to all tenant members, not just admins. The fetch is an HTTP
  # round-trip, so it runs in start_async — a slow token endpoint must not
  # freeze the whole tenant page (the LiveComponent shares the LiveView
  # process).
  def handle_event("fetch_token_now", %{"id" => id}, socket) do
    guard_licensed(socket, fn ->
      case find_profile(socket, id) do
        nil ->
          Logger.warning("Auth profile not found for fetch_token_now: #{id}")
          notify_parent({:error, "Authorization profile not found"})
          {:noreply, socket}

        profile ->
          tenant_id = socket.assigns.tenant.id

          {:noreply,
           socket
           |> assign(:fetching_token_id, profile.id)
           |> start_async(:fetch_token_now, fn ->
             {profile, AuthTokenCache.fetch_now(tenant_id, profile, nil)}
           end)}
      end
    end)
  end

  @impl true
  def handle_async(:fetch_token_now, {:ok, {profile, result}}, socket) do
    # AuthTokenCache mutates external ETS state; the token-status column
    # is rendered from the `token_statuses` assign (not a direct cache
    # read) specifically so LiveView's change tracking re-renders it here.
    socket =
      socket
      |> assign(:fetching_token_id, nil)
      |> refresh_token_statuses()

    case result do
      {:ok, %{suppressed: true}} ->
        notify_parent(
          {:info,
           "Token for #{profile.name} was fetched less than five seconds ago; using that one"}
        )

        {:noreply, socket}

      {:ok, _token} ->
        notify_parent({:success, "Token fetched for #{profile.name}"})
        {:noreply, socket}

      {:error, %{detail: detail}} ->
        Logger.warning("Auth token fetch failed for profile #{profile.id}: #{inspect(detail)}")
        notify_parent({:error, "Token fetch failed: #{detail}"})
        {:noreply, socket}
    end
  end

  def handle_async(:fetch_token_now, {:exit, reason}, socket) do
    Logger.error("Auth token fetch task crashed: #{inspect(reason)}")

    socket =
      socket
      |> assign(:fetching_token_id, nil)
      |> refresh_token_statuses()

    notify_parent({:error, "Token fetch failed unexpectedly"})
    {:noreply, socket}
  end

  # Render helpers (public so the .heex template can call them)

  def grant_type_options, do: @grant_type_options
  def client_auth_method_options, do: @client_auth_method_options

  def grant_type_label(grant_type) do
    key = to_string(grant_type)
    Enum.find_value(@grant_type_options, key, fn {value, label} -> value == key && label end)
  end

  def token_status_label(nil), do: "no token"
  def token_status_label(%{state: :valid, expires_at: nil}), do: "valid"

  def token_status_label(%{state: :valid, expires_at: expires_at}),
    do: "valid until #{Calendar.strftime(expires_at, "%Y-%m-%d %H:%M:%S UTC")}"

  def token_status_label(%{state: :expired}), do: "expired"

  def token_status_label(%{state: :none, last_result: {:error, detail}}),
    do: "last fetch failed: #{detail}"

  def token_status_label(%{state: :none}), do: "no token"

  def secret_label(base_label, editing_profile, display_key) do
    if secret_set?(editing_profile, display_key) do
      "#{base_label} (leave blank to keep current)"
    else
      base_label
    end
  end

  def secret_placeholder(editing_profile, display_key) do
    if secret_set?(editing_profile, display_key), do: "••••••••", else: ""
  end

  defp secret_set?(nil, _display_key), do: false
  defp secret_set?(profile, display_key), do: not is_nil(Map.get(profile, display_key))

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:authorization_tab_notify, msg})
  end

  defp guard_licensed(socket, fun) do
    if socket.assigns.licensed do
      fun.()
    else
      Logger.warning(
        "Refused authorization profile action for tenant #{socket.assigns.tenant.id}: :auth_profiles feature not licensed"
      )

      notify_parent(
        {:error, "Licensing does not cover authorization profiles for this installation"}
      )

      {:noreply, socket}
    end
  end

  defp guard_admin(socket, fun) do
    if socket.assigns.is_admin do
      fun.()
    else
      Logger.warning(
        "Non-admin user #{socket.assigns.current_user.id} attempted an authorization profile write for tenant #{socket.assigns.tenant.id}"
      )

      notify_parent({:error, "You must be a tenant admin to perform this action"})
      {:noreply, socket}
    end
  end

  # Reads the full list, not the visible page: a row on page 2 is still a row
  # the fetch/toggle/delete events have to find.
  defp find_profile(socket, id), do: Enum.find(socket.assigns.all_profiles, &(&1.id == id))

  defp create_profile(params, socket) do
    tenant_id = socket.assigns.tenant.id
    grant_type = params["grant_type"]

    create_attrs =
      params
      |> profile_attrs(grant_type, socket.assigns.timezone)
      |> Map.put(:tenant_id, tenant_id)

    case AuthProfile
         |> Ash.Changeset.for_create(:create, create_attrs,
           tenant: tenant_id,
           actor: socket.assigns.current_user
         )
         |> Ash.create() do
      {:ok, _profile} ->
        socket =
          socket
          |> assign(:show_profile_modal, false)
          |> reload_profiles()

        notify_parent({:success, "Authorization profile created"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create auth profile for tenant #{tenant_id}: #{inspect(error)}")
        {:noreply, assign(socket, :profile_form_error, format_ash_error(error))}
    end
  end

  defp update_profile(profile, params, socket) do
    tenant_id = socket.assigns.tenant.id
    grant_type = params["grant_type"]
    update_attrs = profile_attrs(params, grant_type, socket.assigns.timezone)

    case profile
         |> Ash.Changeset.for_update(:update, update_attrs,
           tenant: tenant_id,
           actor: socket.assigns.current_user
         )
         |> Ash.update() do
      {:ok, _updated_profile} ->
        socket =
          socket
          |> assign(:show_profile_modal, false)
          |> reload_profiles()

        notify_parent({:success, "Authorization profile updated"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update auth profile #{profile.id}: #{inspect(error)}")
        {:noreply, assign(socket, :profile_form_error, format_ash_error(error))}
    end
  end

  defp toggle_profile_enabled(id, socket) do
    tenant_id = socket.assigns.tenant.id
    current_user = socket.assigns.current_user

    case find_profile(socket, id) do
      nil ->
        Logger.warning("Auth profile not found for toggle: #{id}")
        notify_parent({:error, "Authorization profile not found"})
        {:noreply, socket}

      profile ->
        case profile
             |> Ash.Changeset.for_update(:update, %{enabled: !profile.enabled},
               tenant: tenant_id,
               actor: current_user
             )
             |> Ash.update() do
          {:ok, _updated} ->
            action = if profile.enabled, do: "disabled", else: "enabled"
            socket = reload_profiles(socket)
            notify_parent({:success, "Authorization profile #{action}"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to toggle auth profile #{id}: #{inspect(error)}")
            notify_parent({:error, "Failed to update profile: #{format_ash_error(error)}"})
            {:noreply, socket}
        end
    end
  end

  defp delete_profile(id, socket) do
    tenant_id = socket.assigns.tenant.id
    current_user = socket.assigns.current_user

    case profile_to_delete(socket, id) do
      nil ->
        Logger.warning("Auth profile not found for delete: #{id}")
        notify_parent({:error, "Authorization profile not found"})
        {:noreply, socket}

      profile ->
        case Ash.destroy(profile, tenant: tenant_id, actor: current_user) do
          :ok ->
            socket = reload_profiles(socket)
            notify_parent({:success, "Authorization profile deleted"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to delete auth profile #{id}: #{inspect(error)}")
            notify_parent({:error, "Failed to delete authorization profile"})
            {:noreply, socket}
        end
    end
  end

  # Licensed, the listed row is the full record. In delete-only mode the list
  # holds names only, and the destroy action's cache invalidation wants the
  # real row — so it is fetched here, tenant-scoped, the way that mode reads.
  defp profile_to_delete(%{assigns: %{licensed: true}} = socket, id),
    do: find_profile(socket, id)

  defp profile_to_delete(socket, id) do
    tenant_id = socket.assigns.tenant.id

    case Ash.get(AuthProfile, id, tenant: tenant_id, authorize?: false, not_found_error?: false) do
      {:ok, profile} ->
        profile

      {:error, error} ->
        Logger.error("Failed to load auth profile #{id} for delete: #{inspect(error)}")
        nil
    end
  end

  defp reload_profiles(%{assigns: %{licensed: false}} = socket) do
    profiles = load_profile_names(socket.assigns.tenant.id)

    socket
    |> assign(:all_profiles, profiles)
    |> Pagination.assign_page(:profiles, profiles, socket.assigns.profiles_page)
    |> assign(:token_statuses, %{})
  end

  defp reload_profiles(socket) do
    profiles = load_profiles(socket.assigns.tenant.id, socket.assigns.current_user)

    socket
    |> assign(:all_profiles, profiles)
    |> Pagination.assign_page(:profiles, profiles, socket.assigns.profiles_page)
    |> refresh_token_statuses()
  end

  # Token statuses come from an ETS-backed cache external to LiveView assigns
  # (`AuthTokenCache`). Reading it directly inside the template would be
  # skipped by LiveView's change tracking whenever no referenced assign
  # changed (e.g. after "Fetch token now", which mutates the cache but not
  # `profiles`), leaving the column stale. Storing the computed labels in an
  # assign guarantees the column re-renders whenever this function runs.
  defp refresh_token_statuses(socket) do
    tenant_id = socket.assigns.tenant.id

    statuses =
      Map.new(socket.assigns.all_profiles, fn profile ->
        {profile.id, AuthTokenCache.status(tenant_id, profile.id, nil)}
      end)

    assign(socket, :token_statuses, statuses)
  end

  # Delete-only mode (see the moduledoc): unauthorized, tenant-scoped, and
  # nothing but what names a profile on screen.
  defp load_profile_names(tenant_id) do
    query =
      AuthProfile
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.Query.sort(host_pattern: :asc)
      |> Ash.Query.select([:id, :name, :host_pattern, :grant_type, :enabled])

    case Ash.read(query, tenant: tenant_id, authorize?: false) do
      {:ok, profiles} ->
        profiles

      {:error, error} ->
        Logger.error(
          "Failed to load auth profile names for tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp load_profiles(tenant_id, current_user) do
    case AuthProfile.by_tenant(tenant_id,
           tenant: tenant_id,
           actor: current_user,
           load: [
             :display_client_secret,
             :display_password,
             :display_refresh_token,
             :display_static_token
           ]
         ) do
      {:ok, profiles} ->
        profiles

      {:error, error} ->
        Logger.warning("Failed to load auth profiles for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  defp default_profile_form do
    %{
      "name" => "",
      "host_pattern" => "",
      "grant_type" => "oauth2_client_credentials",
      "enabled" => "true",
      "header_prefix" => "Bearer",
      "token_url" => "",
      "client_id" => "",
      "client_secret" => "",
      "scope" => "",
      "client_auth_method" => "body",
      "username" => "",
      "password" => "",
      "refresh_token" => "",
      "static_token" => "",
      "static_token_expires_at" => ""
    }
  end

  defp profile_to_form(profile, timezone) do
    %{
      "name" => profile.name || "",
      "host_pattern" => profile.host_pattern || "",
      "grant_type" => to_string(profile.grant_type),
      "enabled" => to_string(profile.enabled),
      "header_prefix" => profile.header_prefix || "Bearer",
      "token_url" => profile.token_url || "",
      "client_id" => profile.client_id || "",
      "client_secret" => "",
      "scope" => profile.scope || "",
      "client_auth_method" => to_string(profile.client_auth_method || :body),
      "username" => profile.username || "",
      "password" => "",
      "refresh_token" => "",
      "static_token" => "",
      "static_token_expires_at" => datetime_local_value(profile.static_token_expires_at, timezone)
    }
  end

  # Builds the create/update attrs map, including only the fields relevant to
  # the selected grant type. Secrets are only included when non-blank, so
  # blanking a secret field on edit leaves the previously-stored value intact
  # (the resource's change functions only encrypt/overwrite when the argument
  # is present).
  defp profile_attrs(params, grant_type, timezone) do
    is_oauth2 = grant_type in @oauth2_grant_types

    %{
      name: params["name"],
      host_pattern: params["host_pattern"],
      grant_type: grant_type,
      enabled: params["enabled"] == "true",
      # An empty prefix is a choice (a bare token); only an absent field
      # falls back to the default.
      header_prefix: params["header_prefix"] || "Bearer"
    }
    |> maybe_put(:token_url, params["token_url"], is_oauth2)
    |> maybe_put(:client_id, params["client_id"], is_oauth2)
    |> maybe_put(:scope, params["scope"], is_oauth2)
    |> maybe_put(:client_auth_method, params["client_auth_method"], is_oauth2)
    |> maybe_put(:username, params["username"], grant_type == "oauth2_password")
    |> put_expires_at(
      params["static_token_expires_at"],
      timezone,
      grant_type == "static_token"
    )
    |> maybe_put_secret(:client_secret, params["client_secret"], is_oauth2)
    |> maybe_put_secret(:password, params["password"], grant_type == "oauth2_password")
    |> maybe_put_secret(
      :refresh_token,
      params["refresh_token"],
      grant_type == "oauth2_refresh_token"
    )
    |> maybe_put_secret(:static_token, params["static_token"], grant_type == "static_token")
  end

  defp maybe_put(map, _key, _value, false), do: map
  defp maybe_put(map, key, value, true), do: Map.put(map, key, value)

  defp maybe_put_secret(map, key, value, true) do
    if blank?(value), do: map, else: Map.put(map, key, value)
  end

  defp maybe_put_secret(map, _key, _value, false), do: map

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false

  # Handles the static-token expiry attr with three distinct outcomes: a blank
  # input clears the stored expiry (explicit user intent), a parseable input
  # is converted from the user's timezone to UTC, and an unparseable input is
  # logged and SKIPPED — never silently written as nil, which would turn an
  # expiring token into a never-expiring one.
  defp put_expires_at(map, _value, _timezone, false), do: map

  defp put_expires_at(map, value, _timezone, true) when value in [nil, ""],
    do: Map.put(map, :static_token_expires_at, nil)

  defp put_expires_at(map, value, timezone, true) do
    case DatetimeHelpers.parse_datetime(value, timezone) do
      %DateTime{} = dt ->
        Map.put(map, :static_token_expires_at, dt)

      nil ->
        Logger.warning(
          "[AuthorizationTab] Unparseable static-token expiry #{inspect(value)}; " <>
            "keeping the stored value"
        )

        map
    end
  end

  defp datetime_local_value(nil, _timezone), do: ""

  # Stored UTC → the user's local wall-clock for the datetime-local input,
  # mirroring the parse direction in put_expires_at.
  defp datetime_local_value(%DateTime{} = dt, timezone) do
    case DateTime.shift_zone(dt, timezone) do
      {:ok, local} ->
        local

      {:error, reason} ->
        Logger.warning(
          "[AuthorizationTab] Cannot shift expiry to timezone #{inspect(timezone)} " <>
            "(#{inspect(reason)}); displaying UTC"
        )

        dt
    end
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
    |> String.slice(0, 16)
  end

  defp format_ash_error(%Ash.Error.Forbidden{}) do
    "You don't have permission to perform this action"
  end

  defp format_ash_error(%Ash.Error.Invalid{} = error) do
    Enum.map_join(error.errors, ", ", fn
      %{field: field, message: message} when not is_nil(field) ->
        "#{field}: #{message}"

      %{message: message} ->
        message

      err ->
        inspect(err)
    end)
  end

  defp format_ash_error(error) when is_binary(error), do: error
  defp format_ash_error(error), do: inspect(error)
end
