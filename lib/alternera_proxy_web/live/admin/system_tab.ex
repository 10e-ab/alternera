defmodule AlterneraProxyWeb.Admin.SystemTab do
  @moduledoc """
  The Admin panel's System tab: installation-wide settings that are not the
  licence key, over `AlterneraProxy.SystemSettings`. Three cards:

    * **Email** — the SMTP relay outbound mail goes through. Rendered only
      with the `:multi_user` gate (`multi_user?` from `AdminLive`), which is
      also what `SystemSettings.put_email/1` checks before writing.
    * **Allowed upstream addresses** — the hosts the SSRF guard lets
      through (`AlterneraProxy.Proxy.SsrfAllowlist`). **From the environment**
      shows the configured list read-only, with where it came from; **Added
      here** is a textarea of the saved list, read from the database on
      mount (`SystemSettings.read_ssrf_allowlist/0`), checked entry by entry
      on change with `SsrfAllowlist.normalize/1` and saved with
      `SystemSettings.put_ssrf_allowlist/1`, which applies it on every node
      at once. Same gate as Email, rendered and re-checked the same way:
      the card is absent without `:multi_user`, and a save that arrives
      anyway is refused by the facade and logged here.
    * **Assistant** — `AlterneraProxyWeb.Admin.AssistantCard`, a component
      of its own (the tenant page renders it too, in the Free edition).
      Rendered whenever this tab is (`AdminLive` offers the tab for it alone
      while the `:assistant` gate is on, C6).

  `AdminLive.mount/3` is the authorization boundary (a super admin; see its
  moduledoc for the System-only admission).

  ## Form state

  The inputs are the project's `alternera_input` / `alternera_select` /
  `alternera_checkbox`, like the sibling tabs, with field errors passed through
  their `error` attribute from `@errors`.

  The form is a plain params map, not a changeset: `SystemSettings` is a
  facade, and its write is a create-backed upsert in which an attribute that
  is absent from the call falls back to its DEFAULT. A save therefore always
  sends every field, including the relay fields the template hides while
  **Email enabled** is unticked — `@params` carries them across
  `phx-change` events so unticking and saving keeps the relay for later.

  ## Two authentication methods

  **Authentication** picks between a username and password and OAuth2
  (client credentials, sent as SMTP AUTH XOAUTH2). The template shows one
  method's inputs at a time, and the always-send-every-field rule above is
  what makes switching safe: the hidden method's token URL, client id and
  scope (or, the other way round, nothing but the secrets) ride along in
  `@params`, and neither secret is touched unless its own input was filled
  or its own "remove" box ticked — so switching method and saving never wipes
  what the other method had stored.

  ## The secrets

  The SMTP password and the OAuth2 client secret are write-only, in three
  places:

    * `SystemSettings.email/0` returns both decrypted; they are dropped
      before the settings reach the socket, so neither is ever in an assign
      and neither can be rendered.
    * A typed secret is never kept in `@params` either. Each input sits in
      a `phx-update="ignore"` wrapper so the browser keeps what was typed
      across re-renders without the server echoing it back, and the wrapper's
      id carries `@form_version`, which a save bumps to get an empty input.
      The server only learns WHETHER the client-secret input is non-empty
      (`@secret_typed?`, for the "sending will fail" warning).
    * A blank secret on save KEEPS the stored one; the **Remove stored …**
      checkbox is the only way to clear it.

  ## The Microsoft 365 preset

  Offered in OAuth2 mode only. **Directory (tenant) ID** is a helper input,
  not a stored field: **Fill in** validates it loosely (non-blank, only
  letters, digits, dots and hyphens — a GUID or a verified domain, never
  anything that could bend the URL it is spliced into) and then writes the
  token URL, scope, relay, port, TLS and SSL into `@params`, plus the
  username from the sender address when the username is blank. It only fills
  the form, which becomes dirty; nothing is stored until **Save**.

  ## Test email

  `AlterneraProxy.Email.send_test/1` can block for an SMTP timeout, so it runs
  under `start_async/3`. It reads the SAVED settings, so the button is only
  offered while the saved settings have email enabled and is disabled while
  the form differs from them.

  A component's own flash is dropped, so every message is a `notify_*` toast
  (its `push_event` half is what arrives).
  """

  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.NotificationHelpers

  require Logger

  alias AlterneraProxy.Email
  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Proxy.SsrfAllowlist
  alias AlterneraProxy.SystemSettings
  alias AlterneraProxyWeb.UserDocs.Help

  # {value, label}, the shape alternera_select takes
  @tls_options [{"always", "Always"}, {"if_available", "If available"}, {"never", "Never"}]

  @auth_options [
    {"password", "Username and password"},
    {"oauth2_client_credentials", "OAuth2 (client credentials)"}
  ]

  @m365_scope "https://outlook.office365.com/.default"
  @m365_relay "smtp.office365.com"

  # Ash attribute / argument name => form field
  @error_fields %{
    email_enabled: :enabled,
    smtp_relay: :relay,
    smtp_port: :port,
    smtp_username: :username,
    smtp_password: :password,
    clear_smtp_password: :clear_password,
    smtp_tls: :tls,
    smtp_ssl: :ssl,
    email_sender_name: :sender_name,
    email_sender_address: :sender_address,
    smtp_auth: :auth,
    oauth_token_url: :oauth_token_url,
    oauth_client_id: :oauth_client_id,
    oauth_scope: :oauth_scope,
    oauth_client_secret: :oauth_client_secret,
    clear_oauth_client_secret: :clear_oauth_client_secret
  }

  # What "dirty" compares; the two secret inputs are handled separately.
  @compared ~w(enabled relay port username tls ssl sender_name sender_address
               auth oauth_token_url oauth_client_id oauth_scope)

  # `m365_tenant_id`, the preset's helper input, travels in the same form and
  # in @params, but is neither compared nor sent to `put_email/1`.

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:sending_test?, false)
     |> assign(:form_version, 0)
     |> assign(:secret_typed?, false)
     |> assign(:preset_error, nil)
     |> assign(:tls_options, @tls_options)
     |> assign(:auth_options, @auth_options)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:multi_user?, Map.get(assigns, :multi_user?, true))

    socket =
      if socket.assigns.initialized do
        socket
      else
        socket
        |> assign(:initialized, true)
        |> load_saved()
        |> load_ssrf_allowlist()
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("validate", %{"email" => params}, socket) do
    {:noreply,
     socket
     |> assign(:secret_typed?, secret_typed?(params))
     |> assign(:preset_error, nil)
     |> assign_form(merge_params(socket.assigns.params, params), [])}
  end

  # Fills the form for Microsoft 365; stores nothing. See the moduledoc.
  def handle_event("apply_m365_preset", _params, socket) do
    params = socket.assigns.params

    case m365_tenant_id(params["m365_tenant_id"]) do
      {:ok, tenant_id} ->
        filled =
          Map.merge(params, %{
            "auth" => "oauth2_client_credentials",
            "oauth_token_url" =>
              "https://login.microsoftonline.com/#{tenant_id}/oauth2/v2.0/token",
            "oauth_scope" => @m365_scope,
            "relay" => @m365_relay,
            "port" => "587",
            "tls" => "always",
            "ssl" => "false",
            "username" => preset_username(params)
          })

        {:noreply, socket |> assign(:preset_error, nil) |> assign_form(filled, [])}

      {:error, message} ->
        Logger.warning("[Admin.SystemTab] Microsoft 365 preset refused: tenant id #{message}")
        {:noreply, assign(socket, :preset_error, "Directory (tenant) ID " <> message)}
    end
  end

  def handle_event("save", %{"email" => submitted}, socket) do
    params = merge_params(socket.assigns.params, submitted)

    case params |> put_email_params(submitted) |> SystemSettings.put_email() do
      {:ok, _settings} ->
        {:noreply,
         socket
         |> load_saved()
         |> update(:form_version, &(&1 + 1))
         |> assign(:secret_typed?, false)
         |> assign(:preset_error, nil)
         |> notify_success("Email settings saved")}

      {:error, :invalid_auth} ->
        Logger.warning(
          "[Admin.SystemTab] email settings rejected for #{socket.assigns.current_user.id}: " <>
            "unknown authentication method"
        )

        {:noreply,
         socket
         |> assign_form(params, auth: "is not a known authentication method")
         |> notify_error("Email settings were not saved — check the marked fields")}

      {:error, :not_licensed} ->
        Logger.warning(
          "[Admin.SystemTab] email settings not saved for #{socket.assigns.current_user.id}: " <>
            "the multi_user licensing gate is off"
        )

        {:noreply,
         socket
         |> assign_form(params, [])
         |> notify_error("Email settings are gated by licensing and were not saved")}

      {:error, error} ->
        Logger.warning(
          "[Admin.SystemTab] email settings rejected for #{socket.assigns.current_user.id}: " <>
            inspect(error)
        )

        {field_errors, other} = split_errors(error)

        message =
          if other == [] do
            "Email settings were not saved — check the marked fields"
          else
            "Email settings were not saved: " <> ErrorMessage.human(error)
          end

        {:noreply, socket |> assign_form(params, field_errors) |> notify_error(message)}
    end
  end

  def handle_event("send_test", _params, socket) do
    %{saved: saved, dirty?: dirty?, sending_test?: sending?, current_user: user} = socket.assigns

    cond do
      sending? ->
        {:noreply, socket}

      not saved.enabled ->
        Logger.warning("[Admin.SystemTab] test email refused: the saved settings have email off")

        {:noreply,
         notify_error(socket, "Email is off in the saved settings, so nothing was sent")}

      dirty? ->
        Logger.warning("[Admin.SystemTab] test email refused: the form has unsaved changes")

        {:noreply,
         notify_error(socket, "Save the settings first — the test uses the saved settings")}

      true ->
        address = to_string(user.email)

        {:noreply,
         socket
         |> assign(:sending_test?, true)
         |> start_async(:send_test, fn -> {address, Email.send_test(address)} end)}
    end
  end

  # Checks the entries as typed; stores nothing.
  def handle_event("validate_ssrf_allowlist", %{"ssrf_allowlist" => %{"hosts" => text}}, socket)
      when is_binary(text) do
    errors =
      case SsrfAllowlist.normalize(text) do
        {:ok, _hosts} -> []
        {:error, errors} -> errors
      end

    {:noreply, assign_ssrf_form(socket, text, errors)}
  end

  def handle_event("save_ssrf_allowlist", %{"ssrf_allowlist" => %{"hosts" => text}}, socket)
      when is_binary(text) do
    user_id = socket.assigns.current_user.id

    case SystemSettings.put_ssrf_allowlist(text) do
      {:ok, hosts} ->
        Logger.info("[Admin.SystemTab] SSRF allowlist saved by #{user_id}: #{inspect(hosts)}")

        {:noreply,
         socket
         |> assign(:ssrf_read_error?, false)
         |> assign_ssrf_form(Enum.join(hosts, "\n"), [])
         |> notify_success("Saved; applies now on every instance")}

      {:error, {:invalid, errors}} ->
        Logger.warning(
          "[Admin.SystemTab] SSRF allowlist rejected for #{user_id}: #{inspect(errors)}"
        )

        {:noreply,
         socket
         |> assign_ssrf_form(text, errors)
         |> notify_error("Allowed upstream addresses were not saved — check the listed entries")}

      {:error, :not_licensed} ->
        Logger.warning(
          "[Admin.SystemTab] SSRF allowlist not saved for #{user_id}: " <>
            "the multi_user licensing gate is off"
        )

        {:noreply,
         socket
         |> assign_ssrf_form(text, [])
         |> notify_error("Allowed upstream addresses are gated by licensing and were not saved")}

      {:error, error} ->
        Logger.error(
          "[Admin.SystemTab] SSRF allowlist not saved for #{user_id}: #{inspect(error)}"
        )

        {:noreply,
         socket
         |> assign_ssrf_form(text, [])
         |> notify_error(
           "Allowed upstream addresses were not saved: " <> ErrorMessage.human(error)
         )}
    end
  end

  @impl true
  def handle_async(:send_test, {:ok, {address, {:ok, _result}}}, socket) do
    {:noreply,
     socket
     |> assign(:sending_test?, false)
     |> notify_success("Test email sent to #{address}")}
  end

  # `reason` never carries a secret or a token: `Email` and `Email.OAuthToken`
  # return classifications only (their own log lines are redacted there).
  def handle_async(:send_test, {:ok, {address, {:error, reason}}}, socket) do
    Logger.error("[Admin.SystemTab] test email to #{address} failed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:sending_test?, false)
     |> notify_error(test_failure_message(reason, socket.assigns.saved.auth))}
  end

  def handle_async(:send_test, {:exit, reason}, socket) do
    Logger.error("[Admin.SystemTab] test email task exited: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:sending_test?, false)
     |> notify_error("Test email failed — see the server logs for details")}
  end

  ## Allowed upstream addresses card

  # The saved list is read from the database, not the snapshot, so the form
  # shows what is stored even when this node's snapshot lags. When the read
  # fails (`read_ssrf_allowlist/0` logs it) the form falls back to the
  # snapshot and the card says so.
  defp load_ssrf_allowlist(socket) do
    {saved, read_error?} =
      case SystemSettings.read_ssrf_allowlist() do
        {:ok, hosts} ->
          {hosts, false}

        :error ->
          Logger.error(
            "[Admin.SystemTab] saved SSRF allowlist could not be read; " <>
              "showing this node's snapshot"
          )

          {SsrfAllowlist.saved(), true}
      end

    socket
    |> assign(:ssrf_configured, SsrfAllowlist.configured())
    |> assign(:ssrf_source, SsrfAllowlist.configured_source())
    |> assign(:ssrf_read_error?, read_error?)
    |> assign_ssrf_form(Enum.join(saved, "\n"), [])
  end

  defp assign_ssrf_form(socket, text, errors) do
    configured = socket.assigns.ssrf_configured

    socket
    |> assign(:ssrf_form, to_form(%{"hosts" => text}, as: :ssrf_allowlist))
    |> assign(:ssrf_errors, errors)
    |> assign(:ssrf_in_env, Enum.filter(SsrfAllowlist.entries(text), &(&1 in configured)))
  end

  ## State

  # The decrypted secrets stop here: neither ever becomes an assign.
  defp load_saved(socket) do
    saved = Map.drop(SystemSettings.email(), [:password, :oauth_client_secret])

    socket
    |> assign(:saved, saved)
    |> assign_form(saved_params(saved), [])
  end

  defp saved_params(saved) do
    %{
      "enabled" => to_string(saved.enabled),
      "relay" => saved.relay || "",
      "port" => to_string(saved.port),
      "username" => saved.username || "",
      "clear_password" => "false",
      "tls" => to_string(saved.tls),
      "ssl" => to_string(saved.ssl),
      "sender_name" => saved.sender_name || "",
      "sender_address" => saved.sender_address || "",
      "auth" => to_string(saved.auth),
      "oauth_token_url" => saved.oauth_token_url || "",
      "oauth_client_id" => saved.oauth_client_id || "",
      "oauth_scope" => saved.oauth_scope || "",
      "clear_oauth_client_secret" => "false",
      "m365_tenant_id" => ""
    }
  end

  # A phx-change payload is whatever the client sent: keep only the known
  # keys, and only binaries. The two secrets are deliberately not among them.
  defp merge_params(current, incoming) when is_map(incoming) do
    known = Map.keys(current)

    incoming
    |> Map.take(known)
    |> Enum.filter(fn {_key, value} -> is_binary(value) end)
    |> Map.new()
    |> then(&Map.merge(current, &1))
  end

  defp merge_params(current, _incoming), do: current

  defp assign_form(socket, params, errors) do
    params = untick_hidden_remove_box(params)

    socket
    |> assign(:params, params)
    |> assign(:enabled?, params["enabled"] == "true")
    |> assign(:oauth?, params["auth"] == "oauth2_client_credentials")
    |> assign(:dirty?, dirty?(params, socket.assigns.saved))
    |> assign(:errors, Map.new(errors))
    |> assign(:form, to_form(params, as: :email))
  end

  # A "Remove stored …" box that is no longer on screen must not act: ticking
  # it and then switching method — or unticking **Email enabled**, which
  # hides the whole SMTP fieldset — would otherwise delete a secret on save,
  # invisibly. Unticking enabled is meant to PAUSE mail, keeping the relay
  # and both secrets for later, so it unticks both boxes; a method switch
  # only unticks the box the switch took off screen.
  defp untick_hidden_remove_box(%{"enabled" => enabled} = params) when enabled != "true" do
    params
    |> Map.put("clear_password", "false")
    |> Map.put("clear_oauth_client_secret", "false")
  end

  defp untick_hidden_remove_box(%{"auth" => "oauth2_client_credentials"} = params),
    do: Map.put(params, "clear_password", "false")

  defp untick_hidden_remove_box(params),
    do: Map.put(params, "clear_oauth_client_secret", "false")

  # The secret inputs are client-side only (phx-update="ignore"), so a typed
  # but unsaved secret does not count; ticking a "Remove stored …" box does.
  defp dirty?(params, saved) do
    Map.take(params, @compared) != Map.take(saved_params(saved), @compared) or
      params["clear_password"] == "true" or
      params["clear_oauth_client_secret"] == "true"
  end

  # Only whether something is in the client-secret input, never what. The
  # input is absent from the payload exactly when it is not rendered (email
  # unticked, or the password method), and an input that leaves the DOM loses
  # what was typed — so absent means empty.
  defp secret_typed?(%{"oauth_client_secret" => value}) when is_binary(value),
    do: String.trim(value) != ""

  defp secret_typed?(_params), do: false

  defp put_email_params(params, submitted) do
    %{
      enabled: params["enabled"] == "true",
      relay: blank_to_nil(params["relay"]),
      port: parse_port(params["port"]),
      username: blank_to_nil(params["username"]),
      password: submitted_secret(submitted, "password"),
      clear_password: params["clear_password"] == "true",
      tls: params["tls"],
      ssl: params["ssl"] == "true",
      sender_name: String.trim(params["sender_name"]),
      sender_address: blank_to_nil(params["sender_address"]),
      auth: params["auth"],
      oauth_token_url: blank_to_nil(params["oauth_token_url"]),
      oauth_client_id: blank_to_nil(params["oauth_client_id"]),
      oauth_scope: blank_to_nil(params["oauth_scope"]),
      oauth_client_secret: submitted_secret(submitted, "oauth_client_secret"),
      clear_oauth_client_secret: params["clear_oauth_client_secret"] == "true"
    }
  end

  # Straight from the submit payload: a secret is never merged into @params.
  defp submitted_secret(submitted, key) do
    case submitted[key] do
      value when is_binary(value) -> value
      _other -> nil
    end
  end

  ## Microsoft 365 preset

  # A directory id is a GUID; a verified domain works in its place. Anything
  # else — above all a slash, a space, a `?` or a `#` — would bend the token
  # URL it is spliced into, so it is refused rather than escaped.
  defp m365_tenant_id(value) do
    tenant_id = String.trim(value || "")

    cond do
      tenant_id == "" ->
        {:error, "is required for the Microsoft 365 preset"}

      not String.match?(tenant_id, ~r/\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z/) ->
        {:error, "may only contain letters, digits, dots and hyphens"}

      true ->
        {:ok, tenant_id}
    end
  end

  defp preset_username(params) do
    case String.trim(params["username"]) do
      "" -> String.trim(params["sender_address"])
      _present -> params["username"]
    end
  end

  defp blank_to_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  # An unparsable port goes through as typed so the attribute's own type
  # error lands on the field, instead of being silently replaced.
  defp parse_port(value) do
    case Integer.parse(String.trim(value)) do
      {port, ""} -> port
      _other -> value
    end
  end

  ## Errors

  # {[{form field, message}], everything else}
  defp split_errors(%{errors: errors}) when is_list(errors) do
    {fields, other} =
      Enum.split_with(errors, fn error ->
        is_map(error) and Map.has_key?(@error_fields, Map.get(error, :field))
      end)

    by_field =
      Enum.group_by(fields, &Map.fetch!(@error_fields, &1.field), &ErrorMessage.field_message/1)

    {Enum.map(by_field, fn {field, messages} -> {field, Enum.join(messages, ", ")} end), other}
  end

  defp split_errors(error), do: {[], [error]}

  ## Test email failures: token, secret, or SMTP

  defp test_failure_message(:smtp_relay_missing, _auth) do
    "Test email not sent: no SMTP server is configured. Enter the server and save."
  end

  defp test_failure_message(:smtp_password_missing, _auth) do
    "Test email not sent: a username is set but no SMTP password is stored. " <>
      "Enter the password and save."
  end

  defp test_failure_message(:oauth_client_secret_missing, _auth) do
    "Test email not sent: no OAuth2 client secret is stored. Enter the client secret and save."
  end

  defp test_failure_message({:oauth_token, reason}, _auth) do
    "Could not get an access token: " <> describe_token_error(reason)
  end

  defp test_failure_message(reason, auth) do
    "Test email failed: " <> describe_send_error(reason) <> smtp_auth_hint(reason, auth)
  end

  # The shapes `AlterneraProxy.Email.OAuthToken.fetch/1` returns. The
  # endpoint's own `error` / `error_description` are in the server log, not in
  # the reason, so the toast points there.
  defp describe_token_error({:http_error, status}) do
    "the token endpoint answered HTTP #{status}#{token_status_hint(status)}. " <>
      "Its error description is in the server log."
  end

  defp describe_token_error(:transport_error),
    do: "the token endpoint could not be reached (see the server log). Check the token URL."

  defp describe_token_error(:missing_access_token),
    do: "the token endpoint's answer carried no access token"

  defp describe_token_error(:invalid_response),
    do: "the token endpoint did not answer with JSON. Check the token URL."

  defp describe_token_error(:unavailable),
    do: "the token request timed out or the token service is not running"

  defp describe_token_error(_reason), do: "see the server log for details"

  defp token_status_hint(status) when status in [400, 401],
    do: " — usually a wrong client id, client secret, scope or tenant"

  defp token_status_hint(403), do: " — the application is not allowed to request this scope"
  defp token_status_hint(404), do: " — check the token URL"
  defp token_status_hint(_status), do: ""

  # With OAuth2 the token was accepted by the identity provider but refused
  # by the mail server, which is almost always a provider-side permission.
  defp smtp_auth_hint(reason, :oauth2_client_credentials) do
    if auth_failure?(reason) do
      ". The access token was issued but the mail server refused it: check on the provider " <>
        "side that the application may send as this mailbox, that SMTP AUTH is enabled for " <>
        "it, and that Username is that mailbox."
    else
      ""
    end
  end

  defp smtp_auth_hint(_reason, _auth), do: ""

  # gen_smtp nests `:auth_failed` at a depth that depends on its retry and
  # host-list bookkeeping; match it structurally, like `AlterneraProxy.Email`.
  defp auth_failure?(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.any?(&auth_failure?/1)

  defp auth_failure?(:auth_failed), do: true
  defp auth_failure?(_other), do: false

  # gen_smtp reports failures as nested tuples; say which stage failed and
  # keep the relay's own words where there are any.
  defp describe_send_error(:email_disabled), do: "email is off for this installation"

  defp describe_send_error({:no_more_hosts, reason}), do: describe_send_error(reason)

  defp describe_send_error({:permanent_failure, host, :auth_failed}),
    do: "#{host} refused the sign-in (SMTP authentication failed)"

  defp describe_send_error({:retries_exceeded, reason}), do: describe_send_error(reason)

  defp describe_send_error({:network_failure, host, {:error, reason}}),
    do: "could not connect to #{host} (#{describe_posix(reason)})"

  defp describe_send_error({:missing_requirement, host, requirement}),
    do: "#{host} does not offer #{requirement}, which these settings require"

  defp describe_send_error({:unexpected_response, host, response}),
    do: "unexpected response from #{host}: #{printable(response)}"

  defp describe_send_error({kind, host, response})
       when kind in [:permanent_failure, :temporary_failure],
       do: "#{host} refused the message: #{printable(response)}"

  defp describe_send_error({:send, reason}), do: describe_send_error(reason)
  defp describe_send_error(reason) when is_binary(reason), do: reason
  defp describe_send_error(reason) when is_atom(reason), do: describe_posix(reason)
  defp describe_send_error(_reason), do: "see the server logs for details"

  defp describe_posix(:nxdomain), do: "host not found"
  defp describe_posix(:econnrefused), do: "connection refused"
  defp describe_posix(:timeout), do: "timed out"
  defp describe_posix(:etimedout), do: "timed out"
  defp describe_posix(:ehostunreach), do: "host unreachable"
  defp describe_posix(:closed), do: "connection closed"
  defp describe_posix(reason) when is_atom(reason), do: to_string(reason)
  defp describe_posix(reason), do: inspect(reason)

  defp printable(value) when is_binary(value) do
    if String.valid?(value), do: String.trim(value), else: inspect(value)
  end

  defp printable(value) when is_list(value) do
    printable(IO.iodata_to_binary(value))
  rescue
    ArgumentError -> inspect(value)
  end

  defp printable(value), do: inspect(value)
end
