defmodule ReactiveProxyWeb.SignInLive do
  @moduledoc """
  Sign-in page.

  PRO installations render the stock
  `AshAuthentication.Phoenix.Components.SignIn` (email + password, reset
  link), exactly like the library's `SignInLive` this module replaces.

  Free-mode installations are single-user: the page renders a username +
  password form where the only accepted username is `admin` (mapped to the
  super-admin user server-side by
  `ReactiveProxy.Accounts.Preparations.FreeModeAdminSignIn`), and password
  recovery points at the server console instead of email.

  ## Email disabled

  A licensed installation that sends no email
  (`ReactiveProxy.SystemSettings.email_enabled?/0` false) cannot mail a reset
  link, so the stock page must not offer one. `mount/3` puts
  `ReactiveProxyWeb.AuthOverrides.EmailDisabled` in front of the override
  list the router handed over, which switches off both the "Forgot your
  password?" toggle and the reset-request form (see that module for why this
  works at runtime). `reset_path: "/reset"` routes `/reset` to this same
  LiveView with `live_action: :reset`; with the form gone that page would be
  an empty card, so `handle_params/3` sends it back to sign-in, with no flash
  — the page says nothing about why, like the backend, which ignores a reset
  request silently (`Accounts.Actions.GatedRequestPasswordReset`).

  Wired up via `sign_in_route live_view: ReactiveProxyWeb.SignInLive` in the
  router, so the library's session plumbing (overrides, paths, on_mount) is
  unchanged.
  """
  use ReactiveProxyWeb, :live_view

  require Logger

  alias AshAuthentication.Info
  alias AshAuthentication.Phoenix.Components
  alias AshPhoenix.Form
  alias ReactiveProxy.Accounts.Errors.SignInThrottled
  alias ReactiveProxy.Accounts.User
  alias ReactiveProxyWeb.Plugs.ClientIp

  import AshAuthentication.Phoenix.Components.Helpers, only: [auth_path: 5]

  @impl true
  def mount(_params, session, socket) do
    if ReactiveProxy.Admin.setup_pending?() do
      # Fresh installation: no password exists yet — first-run setup claims
      # the install by setting one.
      {:ok, redirect(socket, to: ~p"/setup")}
    else
      mount_sign_in(session, socket)
    end
  end

  defp mount_sign_in(session, socket) do
    overrides = Map.get(session, "overrides", [AshAuthentication.Phoenix.Overrides.Default])
    free_mode? = not ReactiveProxy.Licensing.feature_enabled?(:multi_user)

    # Free mode has its own page with no reset form at all, so the question
    # only matters for the stock component.
    email_reset? = not free_mode? and ReactiveProxy.SystemSettings.email_enabled?()

    overrides =
      if free_mode? or email_reset? do
        overrides
      else
        [ReactiveProxyWeb.AuthOverrides.EmailDisabled | overrides]
      end

    socket =
      socket
      |> assign(overrides: overrides)
      |> assign(:email_reset?, email_reset?)
      |> assign(:page_title, "Sign In")
      |> assign_new(:otp_app, fn -> nil end)
      |> assign(:path, session["path"] || "/")
      |> assign(:reset_path, session["reset_path"])
      |> assign(:register_path, session["register_path"])
      |> assign(:current_tenant, session["tenant"])
      |> assign(:resources, session["resources"])
      |> assign(:context, sign_in_context(session["context"] || %{}, socket))
      |> assign(:auth_routes_prefix, session["auth_routes_prefix"])
      |> assign(:gettext_fn, session["gettext_fn"])
      |> assign(:free_mode?, free_mode?)

    socket =
      if socket.assigns.free_mode? do
        assign_free_mode(socket)
      else
        socket
      end

    {:ok, socket}
  end

  # The sign-in action counts failed attempts per client address
  # (`Preparations.ThrottleSignIn`); a LiveView submit carries no conn, so the
  # address comes from the socket, through the same trusted-proxy rules
  # `Plugs.ClientIp` applies to HTTP requests. Only a connected mount has
  # connect info, and only a connected LiveView can submit.
  defp sign_in_context(context, socket) do
    case get_connect_info(socket, :peer_data) do
      %{address: peer} ->
        forwarded =
          for {"x-forwarded-for", value} <- get_connect_info(socket, :x_headers) || [],
              do: value

        Map.put(
          context,
          :sign_in_client_ip,
          ClientIp.resolve(peer, forwarded)
        )

      _none ->
        context
    end
  end

  @impl true
  # /reset with nothing to reset through: back to sign-in, no hint. Free mode
  # is left as it was (it renders its own page for every live_action).
  def handle_params(_params, _uri, %{assigns: %{live_action: :reset} = assigns} = socket)
      when assigns.free_mode? == false and assigns.email_reset? == false do
    {:noreply, push_navigate(socket, to: ~p"/sign-in")}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  defp assign_free_mode(socket) do
    strategy = Info.strategy!(User, :password)
    subject_name = Info.authentication_subject_name!(User)
    prefix = socket.assigns.auth_routes_prefix

    socket
    |> assign(:strategy, strategy)
    |> assign(:subject_name, subject_name)
    |> assign(:auth_failed?, false)
    |> assign(:throttle_message, nil)
    |> assign(:username, "")
    |> assign(:reset_command, console_reset_command())
    # auth_path only needs the socket when no auth_routes_prefix is
    # configured; the router always passes one, so nil is safe here.
    |> assign(:fallback_action, auth_path(nil, subject_name, prefix, strategy, :sign_in))
    |> assign(
      :sign_in_with_token_action,
      auth_path(nil, subject_name, prefix, strategy, :sign_in_with_token)
    )
    |> assign(:sign_in_token, nil)
    |> assign_free_mode_form()
  end

  defp assign_free_mode_form(socket) do
    strategy = socket.assigns.strategy

    context =
      Map.merge(socket.assigns.context, %{
        strategy: strategy,
        token_type: :sign_in,
        private: %{ash_authentication?: true, skip_remember_me_token_generation: true}
      })

    form =
      strategy.resource
      |> Form.for_action(strategy.sign_in_action_name,
        domain: Info.authentication_domain!(strategy.resource),
        as: "user",
        id: "free-mode-sign-in-form",
        context: context
      )
      |> to_form()

    assign(socket, :form, form)
  end

  @impl true
  def handle_event("submit", %{"user" => params}, socket) do
    case Form.submit(socket.assigns.form, params: params, read_one?: true) do
      # The token goes to the exchange in a POST body, through the hidden
      # form below, never in a URL (the strategy sets sign_in_token_via_post?).
      {:ok, user} when not is_nil(user) ->
        {:noreply, assign(socket, :sign_in_token, user.__metadata__.token)}

      {:ok, nil} ->
        {:noreply, fail_sign_in(socket, params, nil)}

      {:error, form} ->
        {:noreply, fail_sign_in(socket, params, throttle_message(form))}
    end
  end

  defp throttle_message(form) do
    form
    |> AshPhoenix.Form.raw_errors(for_path: :all)
    |> Map.values()
    |> List.flatten()
    |> Enum.find(&SignInThrottled.throttled?/1)
    |> case do
      nil -> nil
      error -> Exception.message(error)
    end
  end

  # Source checkouts have Mix at runtime; compiled releases (Docker) don't —
  # show the reset command that actually exists on this install.
  defp console_reset_command do
    if Code.ensure_loaded?(Mix) do
      "mix reactive_proxy.reset_admin_password"
    else
      ~s|bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"|
    end
  end

  defp fail_sign_in(socket, params, throttle_message) do
    # The generic banner is deliberate: like the stock page, don't reveal
    # whether the username or the password was wrong.
    Logger.warning("Free-mode sign-in failed")

    # Keep the username as the user typed it. Never render the form's own
    # :email value here — the FreeModeAdminSignIn preparation rewrites that
    # argument to the super admin's real email, which must not leak into the
    # page. Raw phx-submit payloads are not limited to what the form can
    # produce, so only accept a binary.
    username =
      case params["email"] do
        value when is_binary(value) -> value
        _other -> ""
      end

    socket
    |> assign(:auth_failed?, true)
    |> assign(:throttle_message, throttle_message)
    |> assign(:username, username)
    |> assign_free_mode_form()
  end

  @impl true
  def render(assigns) do
    ~H"""
    <main class="min-h-screen bg-gray-100 dark:bg-slate-900 flex flex-col">
      <%!-- No <Layouts.app> here, so the new-deploy strip is rendered directly --%>
      <Layouts.new_version_strip :if={@static_changed?} />
      <%= if @free_mode? do %>
        <%!-- This markup intentionally mirrors the AshAuthentication component
        styling from ReactiveProxyWeb.AuthOverrides (raw inputs rather than
        <.input>) so Free and PRO sign-in pages look identical. --%>
        <div class="flex-1 flex flex-col justify-center py-12 px-4 sm:px-6 lg:flex-none lg:px-20 xl:px-24">
          <div class="mx-auto w-full max-w-md">
            <div class="w-full py-6 mb-6 flex items-center justify-center gap-3">
              <img src="/images/reactive-proxy-logo.svg" class="w-10 h-10" alt="" />
              <span class="text-2xl font-bold text-gray-900 dark:text-white">Reactive Proxy</span>
            </div>

            <div
              :if={@auth_failed?}
              id="sign-in-error"
              class="bg-red-100 dark:bg-red-900/50 border border-red-400 dark:border-red-500 rounded-lg p-4 mb-4 text-center"
            >
              <span class="text-red-700 dark:text-red-200 text-sm">
                {@throttle_message || "Incorrect username or password"}
              </span>
            </div>

            <div class="bg-white dark:bg-slate-800 rounded-xl shadow-2xl border border-gray-200 dark:border-slate-700 p-8">
              <h1 class="text-2xl font-bold text-gray-900 dark:text-white mb-6">Sign in</h1>

              <.form
                for={@form}
                id="free-mode-sign-in-form"
                phx-submit="submit"
                action={@fallback_action}
                method="POST"
                class="space-y-4"
              >
                <div class="mb-4">
                  <label
                    for={@form[:email].id}
                    class="block text-sm font-medium text-gray-700 dark:text-slate-300 mb-2"
                  >
                    Username
                  </label>
                  <input
                    type="text"
                    name={@form[:email].name}
                    id={@form[:email].id}
                    value={@username}
                    autofocus
                    autocomplete="username"
                    class="w-full px-4 py-3 bg-gray-50 dark:bg-slate-700 border border-gray-300 dark:border-slate-600 rounded-lg text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-slate-400 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 transition-colors"
                  />
                </div>

                <div class="mb-4">
                  <label
                    for={@form[:password].id}
                    class="block text-sm font-medium text-gray-700 dark:text-slate-300 mb-2"
                  >
                    Password
                  </label>
                  <input
                    type="password"
                    name={@form[:password].name}
                    id={@form[:password].id}
                    autocomplete="current-password"
                    class="w-full px-4 py-3 bg-gray-50 dark:bg-slate-700 border border-gray-300 dark:border-slate-600 rounded-lg text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-slate-400 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 transition-colors"
                  />
                </div>

                <button
                  type="submit"
                  phx-disable-with="Signing in..."
                  class="w-full py-3 px-4 bg-blue-600 hover:bg-blue-500 text-white font-semibold rounded-lg shadow-lg transition-all duration-200 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:ring-offset-2 focus:ring-offset-white dark:focus:ring-offset-slate-800 disabled:opacity-50 disabled:cursor-not-allowed mt-6"
                >
                  Sign in
                </button>
              </.form>

              <.form
                for={%{}}
                id="free-mode-sign-in-with-token-form"
                action={@sign_in_with_token_action}
                method="POST"
                phx-trigger-action={@sign_in_token != nil}
                class="hidden"
              >
                <input type="hidden" name="token" value={@sign_in_token} />
              </.form>
            </div>

            <p class="mt-4 text-sm text-center text-gray-600 dark:text-slate-400">
              Forgot the password? Reset it from the server console:
              <code class="font-mono break-all text-gray-800 dark:text-slate-200">
                {@reset_command}
              </code>
            </p>
          </div>
        </div>
      <% else %>
        <.live_component
          module={Components.SignIn}
          otp_app={@otp_app}
          live_action={@live_action}
          path={@path}
          auth_routes_prefix={@auth_routes_prefix}
          resources={@resources}
          reset_path={@reset_path}
          register_path={@register_path}
          id="sign-in"
          overrides={@overrides}
          current_tenant={@current_tenant}
          context={@context}
          gettext_fn={@gettext_fn}
        />
      <% end %>
    </main>
    """
  end
end
