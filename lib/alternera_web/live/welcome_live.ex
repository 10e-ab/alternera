defmodule AlterneraWeb.WelcomeLive do
  @moduledoc """
  The first time a guest comes in (plan 072 phase 9,
  `stakeholder-login-page.html` screen 3), at `/welcome/:token`, the link
  in the invitation: the guest checks the name others see, how they sign
  in from now on (a link by mail, or a password they set here), and what
  they are told by mail, and "Go to my view" signs them in.

  The invitation's token is AshAuthentication's (the `:invitation`
  strategy). Opening the page only checks it, so a mail scanner that opens
  the link uses nothing up. "Go to my view" saves the choices
  (`GuestLogins.accept/2`), which stops the token in the mail and gives a
  new one, and posts that to the strategy's sign-in route, which uses it
  once and makes the session in the same controller
  as every other sign-in. An invitation that is unknown, opened already or
  past its seven days says so.

  An account that existed before the invitation (a member of another
  tenant) is not signed in by the token and sets no name or password here:
  it signs in as it always does and opens the link again, and "Go to my
  view" then only keeps its mail choices and lets it in
  (`GuestLogins.accept_signed_in/2`).

  "Go to my view" reads the invitation again first: one sent again or
  withdrawn while the page was open says that it does not work, and writes
  nothing.
  """

  use AlterneraWeb, :live_view

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_optional}

  require Logger

  alias Alternera.Accounts.GuestLogins
  alias Alternera.Landscape.Guests

  @impl true
  def mount(%{"token" => token}, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Welcome")
      |> assign(:invitation, token)
      |> assign(:token, token)
      |> assign(:sign_in?, false)
      |> assign(:error, nil)

    case GuestLogins.by_invitation(token) do
      {:ok, login} ->
        case Guests.person_of(login) do
          {:ok, person} ->
            {:ok,
             socket
             |> assign(:state, state_of(login, socket.assigns[:current_user]))
             |> assign(:login, login)
             |> assign(:person, person)
             |> assign(:inviter, inviter(login))
             |> assign(:form, form(person, login))}

          {:error, _} ->
            {:ok, assign(socket, :state, :not_found)}
        end

      {:error, state} ->
        Logger.info("Welcome: an invitation that is #{state} was opened")
        {:ok, assign(socket, :state, state)}
    end
  end

  # A user made for the login and with no other way in opens it here;
  # anyone who can already sign in must be signed in as themselves first.
  defp state_of(login, current_user) do
    cond do
      GuestLogins.first_way_in?(login) -> :open
      current_user == nil -> :sign_in_first
      current_user.id == login.user_id -> :signed_in
      true -> :someone_else
    end
  end

  defp form(person, login) do
    to_form(
      Map.merge(
        %{"name" => person.name, "sign_in_with" => to_string(login.sign_in_with)},
        Guests.welcome_choices(person)
      ),
      as: :welcome
    )
  end

  defp inviter(%{invited_by_id: nil}), do: "The admin"

  defp inviter(login) do
    case Ash.get(Alternera.Accounts.User, login.invited_by_id, actor: Alternera.SystemActor.new()) do
      {:ok, user} -> user.name || to_string(user.email)
      {:error, _} -> "The admin"
    end
  end

  @impl true
  def handle_event("change", %{"welcome" => params}, socket),
    do: {:noreply, assign(socket, :form, to_form(params, as: :welcome))}

  # The browser is posting the sign-in form already.
  def handle_event("go", _params, %{assigns: %{sign_in?: true}} = socket), do: {:noreply, socket}

  def handle_event("go", %{"welcome" => params}, %{assigns: %{state: :open}} = socket) do
    %{invitation: invitation, login: login, person: person} = socket.assigns

    with {:ok, login} <- GuestLogins.by_invitation(invitation),
         {:ok, _person} <- Guests.settle(person, params),
         {:ok, _user, token} <- GuestLogins.accept(login, params) do
      {:noreply, assign(socket, sign_in?: true, error: nil, token: token)}
    else
      {:error, state} when is_atom(state) ->
        {:noreply, no_longer(socket, state)}

      {:error, message} ->
        Logger.warning("Welcome: login #{login.id} could not come in: #{message}")
        {:noreply, assign(socket, error: message, form: to_form(params, as: :welcome))}
    end
  end

  def handle_event("go", %{"welcome" => params}, %{assigns: %{state: :signed_in}} = socket) do
    %{invitation: invitation, login: login, person: person, current_user: user} = socket.assigns

    with {:ok, login} <- GuestLogins.by_invitation(invitation),
         {:ok, _person} <- Guests.settle(person, Map.delete(params, "name")),
         :ok <- GuestLogins.accept_signed_in(login, user) do
      {:noreply, push_navigate(socket, to: "/guest?tenant=#{login.tenant_id}")}
    else
      {:error, state} when is_atom(state) ->
        {:noreply, no_longer(socket, state)}

      {:error, message} ->
        Logger.warning("Welcome: login #{login.id} could not come in: #{message}")
        {:noreply, assign(socket, error: message, form: to_form(params, as: :welcome))}
    end
  end

  def handle_event("go", _params, socket), do: {:noreply, socket}

  defp no_longer(socket, state) do
    Logger.warning(
      "Welcome: the invitation of login #{socket.assigns.login.id} was #{state} when it was accepted"
    )

    assign(socket, state: state, error: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <main class="min-h-screen bg-gray-100 dark:bg-slate-900">
      <div class="alternera-gate">
        <div class="alternera-card alternera-gate-box" id="welcome">
          <div class="alternera-gate-brand">
            <img src="/images/alternera-logo.svg" class="w-7 h-7" alt="" /> Alternera
          </div>
          <%= if @state in [:sign_in_first, :someone_else] do %>
            <h1>Welcome, {first_name(@person.name)}</h1>
            <p :if={@state == :sign_in_first} id="welcome-own-login">
              {@inviter} invited {@login.user.email}, which already has a login here. Sign in as you always do, then open this invitation again.
            </p>
            <p :if={@state == :someone_else} id="welcome-someone-else">
              This invitation is for {@login.user.email}, and you are signed in as {@current_user.email}. Sign out, sign in as {@login.user.email}, then open the link again.
            </p>
            <.link
              :if={@state == :sign_in_first}
              navigate={~p"/sign-in"}
              class="alternera-btn alternera-btn-primary"
              id="welcome-sign-in-first"
            >
              Go to sign in
            </.link>
          <% end %>
          <%= if @state == :signed_in do %>
            <h1>Welcome, {first_name(@person.name)}</h1>
            <p>{@inviter} invited you. You keep signing in as you do now.</p>
            <.callout :if={@error} kind={:error} id="welcome-error">{@error}</.callout>
            <.form
              for={@form}
              id="welcome-form"
              phx-change="change"
              phx-submit="go"
              class="grid gap-4"
            >
              <div>
                <span class="f block text-xs mb-1" style="color:var(--alternera-page-muted)">
                  Tell me by mail about
                </span>
                <label :for={{field, label, hint} <- mail_choices(@person)} class="alternera-opt">
                  <input type="hidden" name={"welcome[#{field}]"} value="false" />
                  <input
                    type="checkbox"
                    class="alternera-check"
                    id={"welcome-#{field}"}
                    name={"welcome[#{field}]"}
                    value="true"
                    checked={@form[field].value == "true"}
                  />
                  <span><span>{label}</span><small :if={hint}>{hint}</small></span>
                </label>
              </div>
              <button type="submit" id="welcome-go" class="alternera-btn alternera-btn-primary">
                Go to my view
              </button>
            </.form>
          <% end %>
          <%= if @state == :open do %>
            <h1>Welcome, {first_name(@person.name)}</h1>
            <p>{@inviter} invited you. Check these things and you are in.</p>
            <.callout :if={@error} kind={:error} id="welcome-error">{@error}</.callout>
            <.form
              for={@form}
              id="welcome-form"
              phx-change="change"
              phx-submit="go"
              class="grid gap-4"
            >
              <div>
                <label class="f" for="welcome-name">Your name, as others see it</label>
                <input
                  id="welcome-name"
                  name="welcome[name]"
                  value={@form[:name].value}
                  class="alternera-input w-full"
                  required
                />
              </div>
              <div>
                <span class="f block text-xs mb-1" style="color:var(--alternera-page-muted)">
                  How you sign in from now on
                </span>
                <div class="alternera-how" role="radiogroup" aria-label="How you sign in">
                  <label>
                    <input
                      class="alternera-radio"
                      type="radio"
                      name="welcome[sign_in_with]"
                      value="link"
                      id="welcome-link"
                      checked={@form[:sign_in_with].value != "password"}
                    />
                    <span>
                      A link to {@login.user.email} each time
                      <small>Nothing to remember. Each link works once, for 15 minutes.</small>
                    </span>
                  </label>
                  <label>
                    <input
                      class="alternera-radio"
                      type="radio"
                      name="welcome[sign_in_with]"
                      value="password"
                      id="welcome-password-way"
                      checked={@form[:sign_in_with].value == "password"}
                    />
                    <span>
                      A password you choose <small>At least 8 characters. Nobody else sees it.</small>
                    </span>
                  </label>
                </div>
              </div>
              <div :if={@form[:sign_in_with].value == "password"} class="grid gap-2">
                <div>
                  <label class="f" for="welcome-password">Password</label>
                  <input
                    id="welcome-password"
                    type="password"
                    name="welcome[password]"
                    autocomplete="new-password"
                    class="alternera-input w-full"
                  />
                </div>
                <div>
                  <label class="f" for="welcome-password-again">The password again</label>
                  <input
                    id="welcome-password-again"
                    type="password"
                    name="welcome[password_confirmation]"
                    autocomplete="new-password"
                    class="alternera-input w-full"
                  />
                </div>
              </div>
              <div>
                <span class="f block text-xs mb-1" style="color:var(--alternera-page-muted)">
                  Tell me by mail about
                </span>
                <label :for={{field, label, hint} <- mail_choices(@person)} class="alternera-opt">
                  <input type="hidden" name={"welcome[#{field}]"} value="false" />
                  <input
                    type="checkbox"
                    class="alternera-check"
                    id={"welcome-#{field}"}
                    name={"welcome[#{field}]"}
                    value="true"
                    checked={@form[field].value == "true"}
                  />
                  <span><span>{label}</span><small :if={hint}>{hint}</small></span>
                </label>
              </div>
              <button type="submit" id="welcome-go" class="alternera-btn alternera-btn-primary">
                Go to my view
              </button>
            </.form>
            <.form
              for={%{}}
              id="welcome-sign-in"
              action={~p"/auth/user/invitation"}
              method="post"
              phx-trigger-action={@sign_in?}
              class="hidden"
            >
              <input type="hidden" name="token" value={@token} />
            </.form>
          <% end %>
          <%= if @state in [:expired, :not_found] do %>
            <h1>
              {if @state == :expired,
                do: "This invitation has run out",
                else: "This invitation does not work"}
            </h1>
            <p>
              {if @state == :expired,
                do: "An invitation works for seven days. Ask whoever invited you to send it again.",
                else:
                  "It may have been opened already, withdrawn or sent again with a new link. If you have a login, sign in."}
            </p>
            <.link
              navigate={~p"/sign-in"}
              class="alternera-btn alternera-btn-secondary"
              id="welcome-sign-in-link"
            >
              Go to sign in
            </.link>
          <% end %>
        </div>
      </div>
    </main>
    """
  end

  @doc false
  def first_name(name), do: name |> String.split() |> List.first() || name

  @doc false
  def mail_choices(person) do
    watched =
      person.roles
      |> Enum.filter(&(&1.part in [:decides, :looks_after, :is_told]))
      |> Enum.map_join(", ", & &1.external_system.name)

    [
      {"alerts", if(watched == "", do: "Alerts on my systems", else: "Alerts on #{watched}"),
       "When one opens and when it is over"},
      {"waiting", "Requests that need my yes, and questions to me", nil},
      {"summary", "A morning summary on working days",
       "The rest, together at 07:00, when there is something"}
    ]
  end
end
