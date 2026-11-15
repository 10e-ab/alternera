defmodule AlterneraProxyWeb.SetupLive do
  @moduledoc """
  First-run setup: claims a fresh installation by setting the bootstrap
  admin's password.

  The seeds create the admin with an unusable random password and
  `setup_pending: true`; while that flag is set, the sign-in page redirects
  here and this (deliberately unauthenticated) page performs the one-shot
  `claim_initial_setup`. Once claimed — or after a console password reset —
  the page just redirects to sign-in. See `docs/FREE_MODE.md` for the
  exposure trade-off (complete setup before exposing the instance).

  The form also takes an optional licence key. It is verified on every
  change so the form can show the right sign-in instructions before the
  claim (a full key means signing in by email, Free mode by the fixed
  `admin` username), and stored only on submit: `Licensing.install_key/1`
  runs first, and a key that does not verify blocks the claim so the
  operator never ends up with a password set and a key silently dropped.
  """
  use AlterneraProxyWeb, :live_view

  require Logger

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Licensing.License
  alias AlterneraProxyWeb.Components.LicenseCard

  on_mount {AlterneraProxyWeb.LiveUserAuth, :live_no_user}

  @impl true
  def mount(_params, _session, socket) do
    case AlterneraProxy.Admin.super_admin() do
      {:ok, %User{setup_pending: true} = admin} ->
        {:ok,
         socket
         |> assign(:error_message, nil)
         |> assign(:seeded_email, to_string(admin.email))
         |> assign(:client_ip, client_ip(socket))
         |> assign(:pro_edition, Licensing.pro_edition?())
         |> assign_license_check("")}

      _claimed_or_error ->
        {:ok, redirect(socket, to: ~p"/sign-in")}
    end
  end

  @impl true
  # Only the key field changes what the page shows before submit; a password
  # keystroke must not re-verify (and re-log) an unchanged key.
  def handle_event("validate", %{"setup_form" => params} = event, socket) do
    key = Map.get(params, "license_key", "")

    if Map.get(event, "_target") == ["setup_form", "license_key"] or
         key != socket.assigns.license_key do
      {:noreply, assign_license_check(socket, key)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("submit", %{"setup_form" => params}, socket) do
    case AlterneraProxy.Admin.super_admin() do
      {:ok, %User{setup_pending: true} = admin} ->
        {key, params} = Map.pop(params, "license_key", "")
        install_then_claim(socket, admin, String.trim(key), params)

      _claimed_or_error ->
        # Claimed between mount and submit (or lookup failed) — never allow
        # a second claim.
        {:noreply, redirect(socket, to: ~p"/sign-in")}
    end
  end

  # Verifies on every change without storing anything. `free_mode?` is what
  # the pasted key would make of the installation: only a full, active key
  # flips sign-in to email (`Licensing.pro?/0` ignores subset keys), so the
  # form mirrors that rule rather than "any key verifies".
  defp assign_license_check(socket, key) do
    check =
      case String.trim(key) do
        "" -> nil
        trimmed -> Licensing.verify(trimmed)
      end

    licensed_by_key? =
      case check do
        {:ok, %License{} = license} ->
          License.active?(license, Date.utc_today()) and
            (License.full?(license) or License.grants?(license, :multi_user))

        _ ->
          false
      end

    socket
    |> assign(:license_key, key)
    |> assign(:license_check, check)
    |> assign(:free_mode?, not (Licensing.feature_enabled?(:multi_user) or licensed_by_key?))
  end

  # Verify first, claim second, store last: a mistyped password must not
  # leave a key behind on an installation whose setup is still pending.
  defp install_then_claim(socket, admin, "", params), do: claim(socket, admin, params, nil)

  defp install_then_claim(socket, admin, key, params) do
    case Licensing.verify(key) do
      {:ok, _license} ->
        claim(socket, admin, params, key)

      {:error, reason} ->
        Logger.warning(
          "First-run setup refused a license key: #{Licensing.describe_error(reason)}"
        )

        {:noreply,
         socket
         |> assign_license_check(key)
         |> assign(:error_message, "License key " <> Licensing.describe_error(reason))}
    end
  end

  defp claim(socket, admin, params, key) do
    admin
    |> Ash.Changeset.for_update(:claim_initial_setup, params, authorize?: false)
    |> Ash.update()
    |> case do
      {:ok, _user} ->
        Logger.warning(
          "First-run setup completed: admin password set by #{socket.assigns.client_ip || "unknown client"}"
        )

        {level, message} = install_after_claim(key)

        {:noreply,
         socket
         |> Phoenix.LiveView.put_flash(level, message)
         |> redirect(to: ~p"/sign-in")}

      {:error, error} ->
        Logger.warning(
          "First-run setup attempt failed: " <>
            AlterneraProxy.ErrorMessage.loggable(error, params)
        )

        {:noreply, assign(socket, :error_message, error_message(error))}
    end
  end

  # The claim is the irreversible step, so the key goes in only after it.
  # The key verified a moment ago; what can still fail here is the store,
  # and that must not hide the fact that the password is set.
  defp install_after_claim(nil), do: {:info, "Password set — sign in with your new password"}

  defp install_after_claim(key) do
    case Licensing.install_key(key) do
      {:ok, %License{} = license} ->
        {:info, claimed_message(license)}

      {:error, reason} ->
        Logger.error(
          "First-run setup could not store the license key: #{Licensing.describe_error(reason)}"
        )

        {:warning,
         "Password set, but the license key " <>
           Licensing.describe_error(reason) <>
           ". Sign in as admin with this password and enter the key on the tenant page."}
    end
  end

  defp claimed_message(%License{} = license) do
    licensed = "Licensed to #{license.name} until #{Date.to_string(license.expires)}."

    if Licensing.feature_enabled?(:multi_user) do
      licensed <> " Sign in with your email and this password"
    else
      licensed <> " Sign in as admin with this password"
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

  defp license_check_line({:ok, %License{} = license}) do
    "Verifies: licensed to #{license.name} until #{Date.to_string(license.expires)} " <>
      "(#{LicenseCard.scope(license)}). Saved when you finish setup."
  end

  defp license_check_line({:error, reason}), do: LicenseCard.problem(reason)

  defp client_ip(socket) do
    case Phoenix.LiveView.get_connect_info(socket, :peer_data) do
      %{address: address} -> address |> :inet.ntoa() |> to_string()
      _unavailable -> nil
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <main class="min-h-screen bg-gray-100 dark:bg-slate-900 flex flex-col">
      <%!-- No <Layouts.app> here, so the new-deploy strip is rendered directly --%>
      <Layouts.new_version_strip :if={@static_changed?} />
      <div class="flex-1 flex flex-col justify-center py-12 px-4 sm:px-6 lg:flex-none lg:px-20 xl:px-24">
        <div class="mx-auto w-full max-w-md">
          <div class="w-full py-6 mb-6 flex items-center justify-center gap-3">
            <img src="/images/alternera-proxy-logo.svg" class="w-10 h-10" alt="" />
            <span class="text-2xl font-bold text-gray-900 dark:text-white">Alternera Proxy</span>
          </div>

          <.callout id="setup-notice" kind={:info} class="mb-4">
            Welcome! Set the administrator password to finish setting up this installation.
          </.callout>

          <.callout :if={@error_message} id="setup-error" kind={:error} class="mb-4">
            {@error_message}
          </.callout>

          <div class="bg-white dark:bg-slate-800 rounded-xl shadow-2xl border border-gray-200 dark:border-slate-700 p-8">
            <h1 class="text-2xl font-bold text-gray-900 dark:text-white mb-6">First-run setup</h1>

            <form id="setup-form" phx-change="validate" phx-submit="submit" class="space-y-4">
              <%!-- The Free edition holds no key: no field, and a key in the
                   params would be refused by Licensing.install_key/1. --%>
              <div :if={@pro_edition} class="mb-4">
                <label
                  for="setup_form_license_key"
                  class="block text-sm font-medium text-gray-700 dark:text-slate-300 mb-2"
                >
                  License key
                </label>
                <textarea
                  id="setup_form_license_key"
                  name="setup_form[license_key]"
                  phx-debounce="300"
                  rows="3"
                  spellcheck="false"
                  autocomplete="off"
                  placeholder="RPL1-…"
                  class="w-full px-4 py-3 bg-gray-50 dark:bg-slate-700 border border-gray-300 dark:border-slate-600 rounded-lg text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-slate-400 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 transition-colors font-mono text-xs"
                >{@license_key}</textarea>
                <p class="mt-1 text-xs text-gray-500 dark:text-slate-400">
                  Optional. Paste it now or later on the tenant page.
                </p>
                <p
                  :if={match?({:ok, _}, @license_check)}
                  id="setup-license-check"
                  data-result="ok"
                  class="mt-1 text-xs text-green-700 dark:text-green-300"
                >
                  {license_check_line(@license_check)}
                </p>
                <p
                  :if={match?({:error, _}, @license_check)}
                  id="setup-license-check"
                  data-result="error"
                  class="mt-1 text-xs text-red-700 dark:text-red-300"
                >
                  {license_check_line(@license_check)}
                </p>
              </div>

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

              <%!-- phx-update="ignore" on the email and password fields: a
                   key change re-renders the form while the key has focus,
                   and LiveView resets every other input to the value the
                   server rendered, which would empty the passwords (never
                   sent back) and put the placeholder email back. --%>
              <div
                :if={not @free_mode?}
                id="setup-form-email-field"
                phx-update="ignore"
                class="mb-4"
              >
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
                id={"setup-form-#{field}-field"}
                phx-update="ignore"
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
    </main>
    """
  end
end
