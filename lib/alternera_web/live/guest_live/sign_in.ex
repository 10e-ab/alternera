defmodule AlterneraWeb.GuestLive.SignIn do
  @moduledoc """
  How a guest signs in (`stakeholder-login-page.html` screen 11), at
  `/guest/sign-in`, under "How I sign in" in the menu under their name:
  the address they sign in with, the way they sign in (a link by mail or a
  password) and when they last did, with "Sign out everywhere".

  The ways are AshAuthentication's strategies on `User` (`:magic_link` and
  `:password`); `Accounts.GuestLogins` switches between them and records
  each change on the login, where the admin sees it. Choosing a way is
  offered only to a user made for guest logins (`GuestLogins.own_way?/1`):
  someone who was a member before keeps the login they had. Every change
  of password ends every session, this one too, so the page sends the
  guest to sign in again.
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Accounts.GuestLogins
  alias AlterneraWeb.PeopleLive.Show, as: PersonShow

  on_mount {AlterneraWeb.GuestAuth, :guest_required}

  @impl true
  def mount(_params, _session, socket) do
    %{current_user: user, guest_login: login} = socket.assigns
    {last, before} = GuestLogins.sign_ins(login)

    {:ok,
     socket
     |> assign(:page_title, "How you sign in")
     |> assign(:own_way?, GuestLogins.own_way?(user))
     |> assign(:way, login.sign_in_with)
     |> assign(:picked, login.sign_in_with)
     |> assign(:link_possible?, GuestLogins.link_possible?())
     |> assign(:invited_by, GuestLogins.invited_by_name(login))
     |> assign(:last_sign_in, last)
     |> assign(:sign_in_before, before)
     |> assign(:devices, GuestLogins.devices(user.id))
     |> assign(:error, nil)
     |> assign(:password_form, to_form(%{}, as: :password))}
  end

  @impl true
  def handle_event("pick", %{"way" => way}, socket) when way in ["link", "password"] do
    {:noreply, socket |> assign(:picked, String.to_existing_atom(way)) |> assign(:error, nil)}
  end

  def handle_event("pick", _params, socket), do: {:noreply, socket}

  def handle_event("use_password", %{"password" => params}, socket) do
    socket.assigns.current_user
    |> GuestLogins.use_password(params)
    |> signed_out(socket, "Your password is set. Sign in with it.")
  end

  def handle_event("change_password", %{"password" => params}, socket) do
    socket.assigns.current_user
    |> GuestLogins.change_password(params)
    |> signed_out(socket, "Your password is changed. Sign in with the new one.")
  end

  def handle_event("use_link", _params, socket) do
    socket.assigns.current_user
    |> GuestLogins.use_link()
    |> signed_out(socket, "From now on you sign in with a link by mail. Ask for one here.")
  end

  def handle_event("sign_out_everywhere", _params, socket) do
    socket.assigns.current_user
    |> GuestLogins.sign_out_own()
    |> signed_out(socket, "You were signed out everywhere. Sign in again to go on.")
  end

  # Each of these ended every session of the user, this one included.
  defp signed_out(:ok, socket, message),
    do: {:noreply, socket |> put_flash(:info, message) |> redirect(to: ~p"/sign-in")}

  defp signed_out({:error, message}, socket, _message) do
    Logger.warning(
      "Guest sign-in page: #{socket.assigns.current_user.id} could not change it: #{message}"
    )

    {:noreply, assign(socket, :error, message)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.guest
      flash={@flash}
      current_user={@current_user}
      person={@person}
      tenants={@guest_tenants}
      tenant_id={@tenant_id}
      clients={@guest_clients}
      active={:sign_in}
    >
      <div class="alternera-page" id="guest-sign-in">
        <div class="alternera-page-titlebar">
          <div>
            <h1 class="alternera-page-title">How you sign in</h1>
            <p class="alternera-page-lede" id="guest-sign-in-lede">
              You sign in as <b>{@current_user.email}</b>.
              <%= if @invited_by do %>
                The address is set by {@invited_by}; ask them if it should be another.
              <% else %>
                Ask whoever invited you if it should be another.
              <% end %>
            </p>
          </div>
        </div>

        <.callout :if={@error} kind={:error} class="mb-4" id="guest-sign-in-error">
          {@error}
        </.callout>

        <div id="guest-way" class="mt-5">
          <.alternera_section title="The way you sign in" class="mb-5">
            <%= if @own_way? do %>
              <form
                id="guest-way-pick"
                phx-change="pick"
                class="alternera-how"
                role="radiogroup"
                aria-label="The way you sign in"
              >
                <label>
                  <input
                    class="alternera-radio"
                    type="radio"
                    name="way"
                    value="link"
                    id="guest-way-link"
                    checked={@picked == :link}
                    disabled={not @link_possible? and @way != :link}
                  />
                  <span>
                    <b>A link by mail</b>
                    <small :if={@link_possible?}>
                      You write your address and get a link that works once, for 15 minutes. Nothing to remember.
                    </small>
                    <small :if={not @link_possible?}>
                      No link by mail can be sent here, so a password is the only way in.
                    </small>
                  </span>
                </label>
                <label>
                  <input
                    class="alternera-radio"
                    type="radio"
                    name="way"
                    value="password"
                    id="guest-way-password"
                    checked={@picked == :password}
                  />
                  <span>
                    <b>A password</b>
                    <small>
                      You choose one, at least 8 characters. {forgot_words(
                        @link_possible?,
                        @invited_by
                      )}
                    </small>
                  </span>
                </label>
              </form>

              <.form
                :if={@picked == :password and @way != :password}
                for={@password_form}
                id="guest-use-password"
                phx-submit="use_password"
                class="flex flex-wrap items-end gap-2 mt-3"
              >
                <.password_field
                  id="guest-new-password"
                  name="password[password]"
                  label="New password"
                />
                <.password_field
                  id="guest-new-password-again"
                  name="password[password_confirmation]"
                  label="Once more"
                />
                <.alternera_button type="submit" size="sm" id="guest-use-password-submit">
                  Use a password
                </.alternera_button>
                <p class="alternera-page-note w-full">
                  You are signed out everywhere, this browser too, and sign in again with it.
                </p>
              </.form>

              <.form
                :if={@picked == :password and @way == :password}
                for={@password_form}
                id="guest-change-password"
                phx-submit="change_password"
                class="flex flex-wrap items-end gap-2 mt-3"
              >
                <.password_field
                  id="guest-current-password"
                  name="password[current_password]"
                  label="Current password"
                  autocomplete="current-password"
                />
                <.password_field
                  id="guest-new-password"
                  name="password[password]"
                  label="New password"
                />
                <.password_field
                  id="guest-new-password-again"
                  name="password[password_confirmation]"
                  label="Once more"
                />
                <.alternera_button
                  type="submit"
                  variant="secondary"
                  size="sm"
                  id="guest-change-password-submit"
                >
                  Change the password
                </.alternera_button>
              </.form>

              <div
                :if={@picked == :link and @way != :link}
                class="flex flex-wrap items-center gap-3 mt-3"
                id="guest-use-link"
              >
                <span class="alternera-page-note grow">
                  Your password stops working, and you are signed out everywhere, this browser too. Ask for a link on the sign-in page to come back in.
                </span>
                <.alternera_button size="sm" id="guest-use-link-submit" phx-click="use_link">
                  Use a link by mail
                </.alternera_button>
              </div>

              <p class="alternera-page-note mt-3" id="guest-way-now">
                {way_words(@way)}
              </p>
            <% else %>
              <p class="text-sm" id="guest-way-own">
                You sign in with the login you had before you were invited. Change your password where you always do.
              </p>
            <% end %>
          </.alternera_section>
        </div>

        <div id="guest-sessions">
          <.alternera_section
            title="Signed in now"
            description={signed_in_words(@last_sign_in, @sign_in_before, @devices)}
          >
            <div class="flex flex-wrap items-center gap-3">
              <span class="grow text-sm">
                If you signed in on a computer that is not yours, sign out everywhere. You are signed out here too, and sign in again.
              </span>
              <.alternera_button
                variant="danger-outline"
                size="sm"
                id="guest-sign-out-everywhere"
                phx-click="sign_out_everywhere"
              >
                Sign out everywhere
              </.alternera_button>
            </div>
          </.alternera_section>
        </div>
      </div>
    </Layouts.guest>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :autocomplete, :string, default: "new-password"

  defp password_field(assigns) do
    ~H"""
    <span>
      <label class="block text-xs alternera-page-muted mb-1" for={@id}>{@label}</label>
      <input
        class="alternera-input-sm w-48"
        type="password"
        id={@id}
        name={@name}
        autocomplete={@autocomplete}
        required
      />
    </span>
    """
  end

  defp way_words(:link), do: "You sign in with a link by mail."
  defp way_words(:password), do: "You sign in with a password."
  defp way_words(_way), do: "You sign in with the login you already had."

  defp forgot_words(true, _invited_by),
    do: "If you forget it, ask for a new one with “Forgot your password?” on the sign-in page."

  defp forgot_words(false, nil), do: "If you forget it, ask whoever invited you."
  defp forgot_words(false, invited_by), do: "If you forget it, ask #{invited_by}."

  defp signed_in_words(nil, _before, devices),
    do: "Not signed in before. " <> devices_words(devices)

  defp signed_in_words(last, nil, devices),
    do: "Last signed in #{PersonShow.login_when(last)}. " <> devices_words(devices)

  defp signed_in_words(last, before, devices) do
    "Last signed in #{PersonShow.login_when(last)}. Before that #{PersonShow.login_when(before)}. " <>
      devices_words(devices)
  end

  defp devices_words(1), do: "Signed in on one browser."
  defp devices_words(n) when n > 1, do: "Signed in on #{n} browsers."
  defp devices_words(_n), do: ""
end
