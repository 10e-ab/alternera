defmodule ReactiveProxyWeb.SetupLive do
  @moduledoc """
  First-run setup: claims a fresh installation by setting the bootstrap
  admin's password.

  The seeds create the admin with an unusable random password and
  `setup_pending: true`; while that flag is set, the sign-in page redirects
  here and this (deliberately unauthenticated) page performs the one-shot
  `claim_initial_setup`. Once claimed — or after a console password reset —
  the page just redirects to sign-in. See `docs/FREE_MODE.md` for the
  exposure trade-off (complete setup before exposing the instance).
  """
  use ReactiveProxyWeb, :live_view

  require Logger

  alias ReactiveProxy.Accounts.User

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_no_user}

  @impl true
  def mount(_params, _session, socket) do
    case ReactiveProxy.Admin.super_admin() do
      {:ok, %User{setup_pending: true} = admin} ->
        {:ok,
         socket
         |> assign(:error_message, nil)
         |> assign(:free_mode?, not ReactiveProxy.Licensing.pro?())
         |> assign(:seeded_email, to_string(admin.email))
         |> assign(:client_ip, client_ip(socket))}

      _claimed_or_error ->
        {:ok, redirect(socket, to: ~p"/sign-in")}
    end
  end

  @impl true
  def handle_event("submit", %{"setup_form" => params}, socket) do
    case ReactiveProxy.Admin.super_admin() do
      {:ok, %User{setup_pending: true} = admin} ->
        claim(socket, admin, params)

      _claimed_or_error ->
        # Claimed between mount and submit (or lookup failed) — never allow
        # a second claim.
        {:noreply, redirect(socket, to: ~p"/sign-in")}
    end
  end

  defp claim(socket, admin, params) do
    admin
    |> Ash.Changeset.for_update(:claim_initial_setup, params, authorize?: false)
    |> Ash.update()
    |> case do
      {:ok, _user} ->
        Logger.warning(
          "First-run setup completed: admin password set by #{socket.assigns.client_ip || "unknown client"}"
        )

        {:noreply,
         socket
         |> Phoenix.LiveView.put_flash(:info, "Password set — sign in with your new password")
         |> redirect(to: ~p"/sign-in")}

      {:error, error} ->
        Logger.warning("First-run setup attempt failed: #{inspect(error, limit: 5)}")
        {:noreply, assign(socket, :error_message, error_message(error))}
    end
  end

  defp error_message(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn error ->
      field = Map.get(error, :field) || "password"
      message = Map.get(error, :message) || "is invalid"
      "#{Phoenix.Naming.humanize(to_string(field))}: #{message}"
    end)
  end

  defp error_message(_error), do: "Could not set the password — check the server logs"

  defp client_ip(socket) do
    case Phoenix.LiveView.get_connect_info(socket, :peer_data) do
      %{address: address} -> address |> :inet.ntoa() |> to_string()
      _unavailable -> nil
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-gray-100 dark:bg-slate-900 flex flex-col">
      <div class="flex-1 flex flex-col justify-center py-12 px-4 sm:px-6 lg:flex-none lg:px-20 xl:px-24">
        <div class="mx-auto w-full max-w-md">
          <div class="w-full py-6 mb-6 flex items-center justify-center gap-3">
            <img src="/images/reactive-proxy-logo.svg" class="w-10 h-10" alt="" />
            <span class="text-2xl font-bold text-gray-900 dark:text-white">Reactive Proxy</span>
          </div>

          <div
            id="setup-notice"
            class="bg-blue-100 dark:bg-blue-900/50 border border-blue-400 dark:border-blue-500 rounded-lg p-4 mb-4 text-center"
          >
            <span class="text-blue-700 dark:text-blue-200 text-sm">
              Welcome! Set the administrator password to finish setting up this installation.
            </span>
          </div>

          <div
            :if={@error_message}
            id="setup-error"
            class="bg-red-100 dark:bg-red-900/50 border border-red-400 dark:border-red-500 rounded-lg p-4 mb-4 text-center"
          >
            <span class="text-red-700 dark:text-red-200 text-sm">{@error_message}</span>
          </div>

          <div class="bg-white dark:bg-slate-800 rounded-xl shadow-2xl border border-gray-200 dark:border-slate-700 p-8">
            <h2 class="text-2xl font-bold text-gray-900 dark:text-white mb-6">First-run setup</h2>

            <form id="setup-form" phx-submit="submit" class="space-y-4">
              <div :if={@free_mode?} class="mb-4">
                <label
                  for="setup_form_username"
                  class="block text-sm font-medium text-gray-700 dark:text-slate-300 mb-2"
                >
                  Username
                </label>
                <input
                  type="text"
                  name="username"
                  id="setup_form_username"
                  value="admin"
                  readonly
                  autocomplete="username"
                  class="w-full px-4 py-3 bg-gray-100 dark:bg-slate-600 border border-gray-300 dark:border-slate-600 rounded-lg text-gray-900 dark:text-white font-mono cursor-not-allowed"
                />
                <p class="mt-1 text-xs text-gray-500 dark:text-slate-400">
                  You will sign in with this username — it is fixed and cannot be changed.
                </p>
              </div>

              <div :if={not @free_mode?} class="mb-4">
                <label
                  for="setup_form_email"
                  class="block text-sm font-medium text-gray-700 dark:text-slate-300 mb-2"
                >
                  Email (your login)
                </label>
                <input
                  type="email"
                  name="setup_form[email]"
                  id="setup_form_email"
                  value={@seeded_email}
                  required
                  autocomplete="username"
                  class="w-full px-4 py-3 bg-gray-50 dark:bg-slate-700 border border-gray-300 dark:border-slate-600 rounded-lg text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-slate-400 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 transition-colors"
                />
                <p class="mt-1 text-xs text-gray-500 dark:text-slate-400">
                  Replace the placeholder with your own address — this becomes your sign-in login.
                </p>
              </div>

              <div
                :for={
                  {field, label} <- [
                    {"password", "Administrator password"},
                    {"password_confirmation", "Confirm password"}
                  ]
                }
                class="mb-4"
              >
                <label
                  for={"setup_form_#{field}"}
                  class="block text-sm font-medium text-gray-700 dark:text-slate-300 mb-2"
                >
                  {label}
                </label>
                <input
                  type="password"
                  name={"setup_form[#{field}]"}
                  id={"setup_form_#{field}"}
                  autocomplete="new-password"
                  class="w-full px-4 py-3 bg-gray-50 dark:bg-slate-700 border border-gray-300 dark:border-slate-600 rounded-lg text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-slate-400 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 transition-colors"
                />
              </div>

              <button
                type="submit"
                phx-disable-with="Setting up..."
                class="w-full py-3 px-4 bg-blue-600 hover:bg-blue-500 text-white font-semibold rounded-lg shadow-lg transition-all duration-200 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:ring-offset-2 focus:ring-offset-white dark:focus:ring-offset-slate-800 disabled:opacity-50 disabled:cursor-not-allowed mt-6"
              >
                Set password and finish setup
              </button>
            </form>
          </div>

          <p :if={@free_mode?} class="mt-4 text-sm text-center text-gray-600 dark:text-slate-400">
            Afterwards, sign in as
            <span class="font-mono text-gray-800 dark:text-slate-200">admin</span>
            with this password.
          </p>
          <p
            :if={not @free_mode?}
            class="mt-4 text-sm text-center text-gray-600 dark:text-slate-400"
          >
            Afterwards, sign in with this email and password.
          </p>
        </div>
      </div>
    </div>
    """
  end
end
