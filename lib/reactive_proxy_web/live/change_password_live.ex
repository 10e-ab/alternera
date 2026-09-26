defmodule ReactiveProxyWeb.ChangePasswordLive do
  @moduledoc """
  Standalone password-change page, styled like the sign-in page.

  Primarily the destination of the `must_change_password` gate: bootstrap and
  console-reset passwords are printed in the open, so the user must replace
  them here before any other page is reachable (`LiveUserAuth` and the
  `:require_password_changed` router plug redirect everything else). Also
  works as a voluntary password-change page.

  On success the `log_out_everywhere` add-on revokes every session, so the
  user is redirected to sign in once with their new password.
  """
  use ReactiveProxyWeb, :live_view

  require Logger

  alias ReactiveProxy.Accounts.User

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_password_change}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:error_message, nil)
     |> assign(:forced?, socket.assigns.current_user.must_change_password)}
  end

  @impl true
  def handle_event("submit", %{"password_form" => params}, socket) do
    current_user = socket.assigns.current_user

    # Reload so hashed_password is selected for the current-password check;
    # the self-read policy allows this.
    with {:ok, user} <- Ash.get(User, current_user.id, actor: current_user),
         {:ok, _updated} <-
           Ash.update(user, params, action: :change_password, actor: current_user) do
      # log_out_everywhere revoked this session too — send the user to sign
      # in with the new password.
      {:noreply,
       socket
       |> Phoenix.LiveView.put_flash(:info, "Password changed — sign in with your new password")
       |> redirect(to: ~p"/sign-in")}
    else
      {:error, error} ->
        Logger.warning(
          "Password change failed for user #{current_user.id}: #{inspect(error, limit: 5)}"
        )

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

  defp error_message(_error), do: "Current password is incorrect"

  @impl true
  def render(assigns) do
    ~H"""
    <main class="min-h-screen bg-gray-100 dark:bg-slate-900 flex flex-col">
      <%!-- No <Layouts.app> here, so the new-deploy strip is rendered directly --%>
      <Layouts.new_version_strip :if={@static_changed?} />
      <div class="flex-1 flex flex-col justify-center py-12 px-4 sm:px-6 lg:flex-none lg:px-20 xl:px-24">
        <div class="mx-auto w-full max-w-md">
          <div class="w-full py-6 mb-6 flex items-center justify-center gap-3">
            <img src="/images/reactive-proxy-logo.svg" class="w-10 h-10" alt="" />
            <span class="text-2xl font-bold text-gray-900 dark:text-white">Reactive Proxy</span>
          </div>

          <div
            :if={@forced?}
            id="change-password-notice"
            class="bg-blue-100 dark:bg-blue-900/50 border border-blue-400 dark:border-blue-500 rounded-lg p-4 mb-4 text-center"
          >
            <span class="text-blue-700 dark:text-blue-200 text-sm">
              The current password was generated for setup or recovery — set your own to continue.
            </span>
          </div>

          <div
            :if={@error_message}
            id="change-password-error"
            class="bg-red-100 dark:bg-red-900/50 border border-red-400 dark:border-red-500 rounded-lg p-4 mb-4 text-center"
          >
            <span class="text-red-700 dark:text-red-200 text-sm">{@error_message}</span>
          </div>

          <div class="bg-white dark:bg-slate-800 rounded-xl shadow-2xl border border-gray-200 dark:border-slate-700 p-8">
            <h1 class="text-2xl font-bold text-gray-900 dark:text-white mb-6">Change password</h1>

            <form id="change-password-form" phx-submit="submit" class="space-y-4">
              <div
                :for={
                  {field, label, autocomplete} <- [
                    {"current_password", "Current password", "current-password"},
                    {"password", "New password", "new-password"},
                    {"password_confirmation", "Confirm new password", "new-password"}
                  ]
                }
                class="mb-4"
              >
                <label
                  for={"password_form_#{field}"}
                  class="block text-sm font-medium text-gray-700 dark:text-slate-300 mb-2"
                >
                  {label}
                </label>
                <input
                  type="password"
                  name={"password_form[#{field}]"}
                  id={"password_form_#{field}"}
                  autocomplete={autocomplete}
                  class="w-full px-4 py-3 bg-gray-50 dark:bg-slate-700 border border-gray-300 dark:border-slate-600 rounded-lg text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-slate-400 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 transition-colors"
                />
              </div>

              <button
                type="submit"
                phx-disable-with="Changing..."
                class="w-full py-3 px-4 bg-blue-600 hover:bg-blue-500 text-white font-semibold rounded-lg shadow-lg transition-all duration-200 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:ring-offset-2 focus:ring-offset-white dark:focus:ring-offset-slate-800 disabled:opacity-50 disabled:cursor-not-allowed mt-6"
              >
                Change password
              </button>
            </form>
          </div>
        </div>
      </div>
    </main>
    """
  end
end
