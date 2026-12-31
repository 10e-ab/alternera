defmodule AlterneraWeb.GuestAuth do
  @moduledoc """
  The `on_mount` of a guest's pages (plan 072 phase 9): a signed-in user
  with a guest membership (role `:guest`), the tenant they are in, the
  login record and the person it is for.

  A user with no guest membership is sent to `/` (a member) or to sign in.
  A guest of several tenants is in the one their `guest_tenant_id` names,
  or the oldest; `?tenant=<id>` on any guest page switches to another of
  them (`User` action `:set_guest_tenant`, after this module checks the
  guest membership). `current_tenant_id`, the tenant a member works in, is
  not touched, so a member of one tenant who is a guest of another keeps
  their member tenant everywhere else (the MCP door included). The page
  dies when the guest is signed out everywhere (`"user_status:<id>"`, as
  for members), leaves the tenant when it is disabled (`:access_changed`)
  or the login there is taken away
  (`{:guest_access_removed, tenant_id}`), and mounts again when a part of
  the person is given, changed or taken away (`{:guest_view_changed,
  tenant_id}`, from `Landscape.People`).

  A tenant that turned Requests off (`Alternera.TenantFeatures`) has no
  guest pages: it is left out of the tenants a guest can be in, and a guest
  with no other lands on `/guest/turned-off`.

  `current_person/1` reads the person again, with its parts, for a page
  that is about to write: a part taken away while the page is open stops
  what it allowed on the next click, not on the next mount.
  """

  import Phoenix.Component, only: [assign: 3]

  import Phoenix.LiveView,
    only: [attach_hook: 4, connected?: 1, push_navigate: 2, put_flash: 3, redirect: 2]

  require Logger

  alias Alternera.Accounts.{GuestLogins, User}
  alias Alternera.Landscape.Guests
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias AlterneraWeb.AccessUnreadableError
  alias AlterneraWeb.GuestLive.Scope

  def on_mount(:guest_required, params, _session, socket) do
    user = socket.assigns[:current_user]

    case user && GuestLogins.guest_memberships(user.id) do
      nil ->
        {:halt, redirect(socket, to: "/sign-in")}

      {:ok, []} ->
        {:halt, redirect(socket, to: "/")}

      {:ok, memberships} ->
        # The guest pages are part of a tenant's Requests.
        case Enum.reject(memberships, &TenantFeatures.off?(&1.tenant_id, :requests)) do
          [] -> {:halt, redirect(socket, to: "/guest/turned-off")}
          memberships -> enter(user, memberships, params, socket)
        end

      # A failed read lets nobody in; it is logged by the read. Not a
      # redirect to sign-in, which sends a signed-in user back here.
      {:error, message} ->
        raise AccessUnreadableError, message <> " Try again in a moment."
    end
  end

  defp enter(user, memberships, params, socket) do
    {user, membership} = pick(user, memberships, params)

    with %{} = login <- GuestLogins.of_user_in(user.id, membership.tenant_id),
         {:ok, person} <- Guests.person_of(login) do
      {:cont,
       socket
       |> assign(:current_user, user)
       |> assign(:guest_login, login)
       |> assign(:guest_tenants, Enum.map(memberships, & &1.tenant))
       |> assign(:person, person)
       |> assign(:guest_clients, Scope.clients(login.tenant_id, person))
       |> assign(:tenant_id, login.tenant_id)
       |> subscribe(user)}
    else
      other ->
        Logger.error(
          "Guest pages: the view of #{user.id} in #{membership.tenant_id} could not be read: #{inspect(other)}"
        )

        raise AccessUnreadableError, "Your view could not be read. Try again in a moment."
    end
  end

  # The tenant asked for, if the user is a guest there; else the current
  # one, if a guest one; else the oldest.
  defp pick(user, memberships, params) do
    asked = params["tenant"]

    case Enum.find(memberships, &(&1.tenant_id == asked)) do
      %{} = membership ->
        {switch(user, membership.tenant_id), membership}

      nil ->
        membership =
          Enum.find(memberships, hd(memberships), &(&1.tenant_id == user.guest_tenant_id))

        {user, membership}
    end
  end

  defp switch(%User{guest_tenant_id: tenant_id} = user, tenant_id), do: user

  defp switch(user, tenant_id) do
    case Ash.update(user, %{guest_tenant_id: tenant_id},
           action: :set_guest_tenant,
           actor: SystemActor.new()
         ) do
      {:ok, user} ->
        user

      {:error, error} ->
        Logger.error(
          "Guest pages: switching #{user.id} to #{tenant_id} failed: #{inspect(error)}"
        )

        user
    end
  end

  defp subscribe(socket, user) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Alternera.PubSub, "user_status:#{user.id}")
      TenantFeatures.subscribe()

      socket
      |> attach_hook(:guest_status, :handle_info, &status/2)
      |> attach_hook(:guest_picture, :handle_info, &picture_saved/2)
      |> attach_hook(:guest_uri, :handle_params, fn _params, uri, socket ->
        {:cont, assign(socket, :guest_uri, uri)}
      end)
    else
      socket
    end
  end

  # The guest saved their picture (`PictureSetting`): their person again,
  # with its parts, so the menu and the page show the new one.
  defp picture_saved({:picture_saved, %{id: id}}, %{assigns: %{person: %{id: id}}} = socket) do
    case Guests.person_of(socket.assigns.guest_login) do
      {:ok, person} -> {:halt, assign(socket, :person, person)}
      _other -> {:halt, socket}
    end
  end

  defp picture_saved(_message, socket), do: {:cont, socket}

  defp status(message, socket) when message in [:sessions_revoked, :user_disabled] do
    {:halt,
     socket
     |> put_flash(:info, "You were signed out.")
     |> redirect(to: "/sign-in")}
  end

  defp status({:guest_access_removed, tenant_id}, %{assigns: %{tenant_id: tenant_id}} = socket) do
    {:halt,
     socket
     |> put_flash(:info, "Your view of this tenant was taken away.")
     |> redirect(to: "/guest")}
  end

  # A role, the tenant's `disabled` or what it masks changed. Only a guest no
  # longer let into this tenant is moved: the others keep what they are
  # writing.
  defp status(:access_changed, socket) do
    if let_in?(socket.assigns.current_user.id, socket.assigns.tenant_id),
      do: {:halt, socket},
      else: {:halt, redirect(socket, to: "/guest")}
  end

  # The tenant turned Requests off, and the guest pages with it.
  defp status(
         {:tenant_features_changed, tenant_id, :requests, false},
         %{assigns: %{tenant_id: tenant_id}} = socket
       ),
       do: {:halt, redirect(socket, to: "/guest/turned-off")}

  defp status({:tenant_features_changed, _tenant_id, _id, _on?}, socket), do: {:halt, socket}

  # A part given, changed or taken away: the page mounts again, so it shows
  # what the person has now. A page about a system no longer theirs then
  # says it is not found.
  defp status({:guest_view_changed, tenant_id}, %{assigns: %{tenant_id: tenant_id}} = socket) do
    {:halt,
     socket
     |> put_flash(:info, "What you can see here changed.")
     |> push_navigate(to: here(socket))}
  end

  defp status(_message, socket), do: {:cont, socket}

  defp here(socket) do
    case socket.assigns[:guest_uri] do
      uri when is_binary(uri) ->
        %URI{path: path, query: query} = URI.parse(uri)
        if query, do: path <> "?" <> query, else: path

      _ ->
        "/guest"
    end
  end

  @doc """
  The person of the page's login, read again with its parts, or `:gone`
  when the login or the person is no longer there, or the tenant lets the
  guest in no longer.
  """
  @spec current_person(Phoenix.LiveView.Socket.t()) :: {:ok, term()} | :gone
  def current_person(socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with true <- let_in?(user.id, tenant_id),
         %{} = login <- GuestLogins.of_user_in(user.id, tenant_id),
         {:ok, person} <- Guests.person_of(login) do
      {:ok, person}
    else
      other ->
        Logger.warning(
          "Guest pages: the view of #{user.id} in #{tenant_id} is gone: #{inspect(other)}"
        )

        :gone
    end
  end

  # An enabled guest membership in the tenant, itself enabled. A failed read,
  # logged by `guest_memberships/1`, lets nobody in.
  defp let_in?(user_id, tenant_id) do
    case GuestLogins.guest_memberships(user_id) do
      {:ok, memberships} -> Enum.any?(memberships, &(&1.tenant_id == tenant_id))
      {:error, _message} -> false
    end
  end
end
