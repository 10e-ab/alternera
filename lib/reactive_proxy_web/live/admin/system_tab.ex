defmodule ReactiveProxyWeb.Admin.SystemTab do
  @moduledoc """
  The Admin panel's System tab: installation-wide settings that are not the
  licence key, over `ReactiveProxy.SystemSettings`. Three cards:

    * **Email** — the SMTP relay outbound mail goes through. Rendered only
      with the `:multi_user` gate (`multi_user?` from `AdminLive`), which is
      also what `SystemSettings.put_email/1` checks before writing.
    * **Allowed upstream addresses** — the hosts the SSRF guard lets
      through (`ReactiveProxy.Proxy.SsrfAllowlist`). **From the environment**
      shows the configured list read-only, with where it came from; **Added
      here** is a textarea of the saved list, read from the database on
      mount (`SystemSettings.read_ssrf_allowlist/0`), checked entry by entry
      on change with `SsrfAllowlist.normalize/1` and saved with
      `SystemSettings.put_ssrf_allowlist/1`, which applies it on every node
      at once. Same gate as Email, rendered and re-checked the same way:
      the card is absent without `:multi_user`, and a save that arrives
      anyway is refused by the facade and logged here.
    * **Assistant** (spec 057, C2; backends spec 059) — the installation
      switch, the conversation retention and the backends
      (`ReactiveProxy.Assistant.Backends`): per backend a switch and its
      status (`Backends.problem/1`; for the coding agent what detection found,
      `ReactiveProxy.Assistant.Availability`), the Anthropic model, effort
      and key, the OpenAI-compatible base URL, model, reasoning and key, and the
      default backend. All saved with one `SystemSettings.put_assistant/1`
      call, which gets the whole `backends` map (each backend's stored
      config with the form's fields put over it, so a key the form does not
      show survives). Rendered whenever this tab is (`AdminLive` offers the
      tab for it alone while the `:assistant` gate is on, C6). The
      switch is always editable: with no backend ready the assistant stays
      off however it is set, and the card says so.

      The two API keys follow the email secrets' rules below: never in an
      assign, each input in a `phx-update="ignore"` wrapper whose id carries
      `@assistant_form_version` (bumped by a save), a blank key keeps the
      stored one, and **Remove the stored key** is the only way to clear it.
      A key set by the environment (`ASSISTANT_ANTHROPIC_API_KEY`,
      `ASSISTANT_OPENAI_API_KEY`) wins over a stored one, and the card says
      so instead of offering the removal.

  `AdminLive.mount/3` is the authorization boundary (a super admin; see its
  moduledoc for the System-only admission).

  ## Form state

  The inputs are the project's `reactive_input` / `reactive_select` /
  `reactive_checkbox`, like the sibling tabs, with field errors passed through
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

  `ReactiveProxy.Email.send_test/1` can block for an SMTP timeout, so it runs
  under `start_async/3`. It reads the SAVED settings, so the button is only
  offered while the saved settings have email enabled and is disabled while
  the form differs from them.

  A component's own flash is dropped, so every message is a `notify_*` toast
  (its `push_event` half is what arrives).
  """

  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.NotificationHelpers

  require Logger

  alias ReactiveProxy.Assistant.Availability
  alias ReactiveProxy.Assistant.Backends
  alias ReactiveProxy.Email
  alias ReactiveProxy.ErrorMessage
  alias ReactiveProxy.Proxy.SsrfAllowlist
  alias ReactiveProxy.SystemSettings
  alias ReactiveProxyWeb.UserDocs.Help

  # {value, label}, the shape reactive_select takes
  @tls_options [{"always", "Always"}, {"if_available", "If available"}, {"never", "Never"}]

  @auth_options [
    {"password", "Username and password"},
    {"oauth2_client_credentials", "OAuth2 (client credentials)"}
  ]

  # The installation's default reasoning level per API backend: the levels
  # the sidebar offers per conversation (`Backends.efforts/1`), after "the
  # model's default", which sends nothing. The OpenAI-compatible one goes
  # as `reasoning_effort` only when set, since some services refuse the
  # field; its "none" turns a thinking model's thinking off (Ollama honours
  # it, and ignores a `think` field there).
  @effort_options [{"", "The model's default"} | Backends.efforts("anthropic_api")]
  @reasoning_options [{"", "The model's default"} | Backends.efforts("openai_api")]

  # Backend id => {key form field, clear form field, its environment variable}
  @api_key_fields %{
    "anthropic_api" =>
      {"anthropic_api_key", "clear_anthropic_api_key", "ASSISTANT_ANTHROPIC_API_KEY"},
    "openai_api" => {"openai_api_key", "clear_openai_api_key", "ASSISTANT_OPENAI_API_KEY"}
  }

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
     |> assign(:assistant_form_version, 0)
     |> assign(:effort_options, @effort_options)
     |> assign(:reasoning_options, @reasoning_options)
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
        |> load_assistant()
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("validate_assistant", %{"assistant" => params}, socket) do
    {:noreply, assign_assistant_form(socket, params, assistant_errors(params))}
  end

  # Fills a backend's "Models users may pick" from its provider's list, in
  # the form only: nothing is saved until Save.
  def handle_event("fetch_models", %{"backend" => backend}, socket)
      when backend in ["claude_code", "anthropic_api", "openai_api"] do
    user_id = socket.assigns.current_user.id

    case Backends.fetch_models(backend) do
      {:ok, []} ->
        Logger.warning("[Admin.SystemTab] #{backend} model list was empty (#{user_id})")
        {:noreply, notify_error(socket, "The provider listed no models.")}

      {:ok, models} ->
        Logger.info("[Admin.SystemTab] #{length(models)} #{backend} models fetched by #{user_id}")

        params =
          Map.put(
            socket.assigns.assistant_form.params,
            "#{backend}_models",
            Enum.join(models, ", ")
          )

        {:noreply,
         socket
         |> assign_assistant_form(params, socket.assigns.assistant_errors)
         |> notify_success(
           "#{length(models)} models filled in. Remove the ones not to offer, then Save."
         )}

      {:error, reason} ->
        Logger.warning(
          "[Admin.SystemTab] #{backend} models not fetched for #{user_id}: #{inspect(reason)}"
        )

        {:noreply, notify_error(socket, "Models not fetched: " <> fetch_error(reason))}
    end
  end

  def handle_event("redetect_agent", _params, socket) do
    detection = Availability.redetect()

    Logger.info(
      "[Admin.SystemTab] coding agent detected again by #{socket.assigns.current_user.id}: " <>
        inspect(Map.take(detection, [:found?, :executable, :reason]))
    )

    socket = load_assistant(socket)

    {:noreply,
     if(detection.found?,
       do: notify_success(socket, "Coding agent found"),
       else:
         notify_error(socket, "No coding agent found: " <> agent_reason_text(detection.reason))
     )}
  end

  def handle_event("save_assistant", %{"assistant" => params}, socket) do
    user_id = socket.assigns.current_user.id

    errors =
      case {assistant_errors(params), check_executable(params)} do
        {errors, :ok} -> errors
        {errors, {:error, message}} -> Map.put_new(errors, :claude_code_executable, message)
      end

    case errors do
      errors when errors == %{} ->
        path_changed? = executable_changed?(params)

        case SystemSettings.put_assistant(put_assistant_params(params)) do
          {:ok, _settings} ->
            Logger.info("[Admin.SystemTab] assistant settings saved by #{user_id}")

            if path_changed? do
              Logger.info(
                "[Admin.SystemTab] coding agent path set by #{user_id}: " <>
                  inspect(trimmed(params["claude_code_executable"]))
              )

              Availability.redetect()
            end

            {:noreply,
             socket
             |> load_assistant()
             |> update(:assistant_form_version, &(&1 + 1))
             |> notify_success("Assistant settings saved")}

          {:error, error} ->
            Logger.error(
              "[Admin.SystemTab] assistant settings not saved for #{user_id}: #{inspect(error)}"
            )

            {:noreply,
             socket
             |> assign_assistant_form(params, %{})
             |> notify_error("Assistant settings were not saved: " <> ErrorMessage.human(error))}
        end

      errors ->
        Logger.warning(
          "[Admin.SystemTab] assistant settings rejected for #{user_id}: #{inspect(errors)}"
        )

        {:noreply,
         socket
         |> assign_assistant_form(params, errors)
         |> notify_error("Assistant settings were not saved — check the marked fields")}
    end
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

  ## Assistant card

  defp load_assistant(socket) do
    saved = SystemSettings.assistant()
    anthropic = Map.get(saved.backends, "anthropic_api") || %{}
    openai = Map.get(saved.backends, "openai_api") || %{}
    claude = Map.get(saved.backends, "claude_code") || %{}

    socket
    |> assign(:assistant_saved, saved)
    |> assign(:agent_configured_path, Availability.configured_executable())
    |> assign(:agent_found?, Availability.found?())
    |> assign(:agent_executable, Availability.executable())
    |> assign(:agent_version, leading_version(Availability.version()))
    |> assign(:agent_reason, Availability.reason())
    |> assign(:in_container?, Availability.in_container?())
    |> assign(:backend_ids, Backends.ids())
    |> assign(:backend_options, Enum.map(Backends.ids(), &{&1, Backends.label(&1)}))
    |> assign(:backend_problems, Map.new(Backends.ids(), &{&1, Backends.problem(&1)}))
    |> assign(:usable_backends, Backends.usable())
    |> assign(:anthropic_default_model, Backends.default_model("anthropic_api"))
    |> assign(:api_key_env, %{
      "anthropic_api" => SystemSettings.assistant_api_key_from_env?("anthropic_api"),
      "openai_api" => SystemSettings.assistant_api_key_from_env?("openai_api")
    })
    |> assign_assistant_form(
      %{
        "enabled" => to_string(saved.enabled),
        "retention_days" => to_string(saved.retention_days),
        "default_backend" => saved.default_backend,
        "claude_code_enabled" => to_string(Backends.enabled?("claude_code")),
        "claude_code_executable" => string_value(claude["executable"]),
        "claude_code_models" => Enum.join(Backends.models("claude_code"), ", "),
        "anthropic_api_models" => Enum.join(Backends.models("anthropic_api"), ", "),
        "openai_api_models" => Enum.join(Backends.models("openai_api"), ", "),
        "anthropic_api_enabled" => to_string(Backends.enabled?("anthropic_api")),
        "anthropic_api_model" => string_value(anthropic["model"]),
        "anthropic_api_effort" => string_value(anthropic["effort"]),
        "openai_api_enabled" => to_string(Backends.enabled?("openai_api")),
        "openai_api_base_url" => string_value(openai["base_url"]),
        "openai_api_model" => string_value(openai["model"]),
        "openai_api_effort" => string_value(openai["effort"]),
        "clear_anthropic_api_key" => "false",
        "clear_openai_api_key" => "false"
      },
      %{}
    )
  end

  # The typed keys never reach an assign: their inputs keep what was typed
  # themselves (phx-update="ignore").
  defp assign_assistant_form(socket, params, errors) do
    params = Map.drop(params, ["anthropic_api_key", "openai_api_key"])

    socket
    |> assign(:assistant_form, to_form(params, as: :assistant))
    |> assign(:assistant_errors, errors)
  end

  defp assistant_errors(params) do
    %{}
    |> put_error_if(
      parse_retention(params["retention_days"]) == :error,
      :retention_days,
      "must be a whole number of days from 1 to 3650"
    )
    |> put_error_if(
      not valid_base_url?(params["openai_api_base_url"]),
      :openai_api_base_url,
      "must be an http:// or https:// address"
    )
    |> put_error_if(
      not valid_executable_path?(params["claude_code_executable"]),
      :claude_code_executable,
      "must be an absolute path, such as /usr/local/bin/<program>"
    )
    |> put_error_if(
      Map.has_key?(params, "default_backend") and params["default_backend"] not in Backends.ids(),
      :default_backend,
      "is not a known backend"
    )
    |> put_error_if(
      Map.has_key?(params, "anthropic_api_effort") and
        params["anthropic_api_effort"] not in Enum.map(@effort_options, &elem(&1, 0)),
      :anthropic_api_effort,
      "is not a known effort"
    )
    |> put_error_if(
      Map.has_key?(params, "openai_api_effort") and
        params["openai_api_effort"] not in Enum.map(@reasoning_options, &elem(&1, 0)),
      :openai_api_effort,
      "is not a known reasoning setting"
    )
  end

  defp put_error_if(errors, true, field, message), do: Map.put(errors, field, message)
  defp put_error_if(errors, false, _field, _message), do: errors

  defp valid_executable_path?(value) do
    case trimmed(value) do
      "" -> true
      path -> Path.type(path) == :absolute
    end
  end

  # A changed, non-empty path must point at a program that answers
  # `--version`, checked before anything is saved: the proxy runs that
  # program for every turn. The configuration's path, when set, wins and the
  # field is not sent.
  defp check_executable(params) do
    stored = Availability.stored_executable() || ""
    path = trimmed(params["claude_code_executable"])

    cond do
      not Map.has_key?(params, "claude_code_executable") ->
        :ok

      Availability.configured_executable() != nil ->
        :ok

      path == "" or path == stored ->
        :ok

      true ->
        case Availability.detect(executable: path) do
          %{found?: true} -> :ok
          %{reason: reason} -> {:error, "cannot be used: " <> agent_reason_text(reason)}
        end
    end
  end

  defp executable_changed?(params) do
    Map.has_key?(params, "claude_code_executable") and
      trimmed(params["claude_code_executable"]) != (Availability.stored_executable() || "")
  end

  defp valid_base_url?(value) do
    case trimmed(value) do
      "" ->
        true

      url ->
        case URI.parse(url) do
          %URI{scheme: scheme, host: host}
          when scheme in ["http", "https"] and host not in [nil, ""] ->
            true

          _ ->
            false
        end
    end
  end

  # One call with every field. `backends` replaces the stored map, so each
  # backend's stored config is the base the form's fields go over.
  defp put_assistant_params(params) do
    {:ok, days} = parse_retention(params["retention_days"])
    stored = SystemSettings.assistant().backends

    backends =
      stored
      |> put_backend("claude_code", claude_code_config(params))
      |> put_backend("anthropic_api", %{
        "enabled" => params["anthropic_api_enabled"] == "true",
        "model" => trimmed(params["anthropic_api_model"]),
        "effort" => trimmed(params["anthropic_api_effort"]),
        "models" => model_list(params["anthropic_api_models"])
      })
      |> put_backend("openai_api", %{
        "enabled" => params["openai_api_enabled"] == "true",
        "base_url" => trimmed(params["openai_api_base_url"]),
        "model" => trimmed(params["openai_api_model"]),
        "effort" => trimmed(params["openai_api_effort"]),
        "models" => model_list(params["openai_api_models"])
      })

    base = %{
      retention_days: days,
      backends: backends,
      default_backend: params["default_backend"] || "claude_code",
      anthropic_api_key: params["anthropic_api_key"] || "",
      clear_anthropic_api_key: params["clear_anthropic_api_key"] == "true",
      openai_api_key: params["openai_api_key"] || "",
      clear_openai_api_key: params["clear_openai_api_key"] == "true"
    }

    case params["enabled"] do
      value when value in ["true", "false"] -> Map.put(base, :enabled, value == "true")
      _ -> base
    end
  end

  # The path is left as stored when the field was not sent (the
  # configuration's path is in force and the field is disabled).
  defp claude_code_config(params) do
    config = %{
      "enabled" => params["claude_code_enabled"] == "true",
      "models" => model_list(params["claude_code_models"])
    }

    case Map.fetch(params, "claude_code_executable") do
      {:ok, path} -> Map.put(config, "executable", trimmed(path))
      :error -> config
    end
  end

  # "opus, sonnet" -> ["opus", "sonnet"], duplicates and blanks dropped.
  defp model_list(value) do
    value
    |> trimmed()
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp fetch_error(:no_key), do: "no API key is set"
  defp fetch_error({:http, status, _body}), do: "the provider answered HTTP #{status}"
  defp fetch_error({:unreachable, _error}), do: "the provider could not be reached"
  defp fetch_error(other), do: inspect(other)

  defp models_placeholder("claude_code"), do: "opus, sonnet"
  defp models_placeholder("anthropic_api"), do: "claude-opus-5-5, claude-sonnet-5-5"
  defp models_placeholder(_id), do: "the server's model names"

  defp put_backend(backends, id, fields) do
    Map.put(backends, id, Map.merge(Map.get(backends, id) || %{}, fields))
  end

  defp trimmed(value) when is_binary(value), do: String.trim(value)
  defp trimmed(_value), do: ""

  defp string_value(value) when is_binary(value), do: value
  defp string_value(_value), do: ""

  defp parse_retention(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {days, ""} when days in 1..3650 -> {:ok, days}
      _ -> :error
    end
  end

  defp parse_retention(_value), do: :error

  # The agent's `--version` line also carries its product name; the card
  # shows the version number alone.
  defp leading_version(nil), do: nil

  defp leading_version(line) do
    case Regex.run(~r/\d+(?:\.\d+)+/, line) do
      [version] -> version
      _ -> nil
    end
  end

  # The project's own fields (`reactive_input`, `reactive_select`,
  # `reactive_checkbox`), as the Email card uses. Each sits in a
  # `<id>-wrap` element, which holds its error line.
  attr :id, :string, required: true
  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :placeholder, :string, default: nil
  attr :error, :string, default: nil
  attr :help, :string, default: nil
  attr :disabled, :boolean, default: false

  defp assistant_text_field(assigns) do
    ~H"""
    <div id={"#{@id}-wrap"}>
      <.reactive_input
        id={@id}
        name={@field.name}
        label={@label}
        value={@field.value}
        placeholder={@placeholder}
        error={@error}
        help={@help}
        disabled={@disabled}
        autocomplete="off"
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true
  attr :error, :string, default: nil
  attr :help, :string, default: nil

  defp assistant_select_field(assigns) do
    ~H"""
    <div id={"#{@id}-wrap"}>
      <.reactive_select
        id={@id}
        name={@field.name}
        label={@label}
        value={@field.value}
        options={@options}
        error={@error}
        help={@help}
      />
    </div>
    """
  end

  # Write-only, like the SMTP password: the wrapper's phx-update="ignore"
  # keeps what was typed, and a save bumps `version` for an empty input.
  attr :backend, :string, required: true
  attr :id_prefix, :string, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :version, :integer, required: true
  attr :stored?, :boolean, required: true
  attr :from_env?, :boolean, required: true

  defp assistant_key_field(assigns) do
    assigns =
      assigns
      |> assign(:key_field, api_key_field(assigns.backend))
      |> assign(:clear_field, api_key_clear_field(assigns.backend))
      |> assign(:env_var, api_key_env_var(assigns.backend))

    ~H"""
    <div>
      <div id={"#{@id_prefix}-key-wrap-#{@version}"} phx-update="ignore">
        <.reactive_input
          id={"#{@id_prefix}-key"}
          name={"assistant[#{@key_field}]"}
          label="API key"
          type="password"
          value=""
          autocomplete="new-password"
        />
      </div>
      <p
        :if={@from_env?}
        id={"#{@id_prefix}-key-env"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300"
      >
        Set by the environment (<code class="font-mono">{@env_var}</code>). It is used instead
        of a key entered here.
      </p>
      <p
        :if={@stored? and not @from_env?}
        id={"#{@id_prefix}-key-stored"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300"
      >
        A key is stored. Leave this empty to keep it.
      </p>
      <.reactive_checkbox
        :if={@stored? and not @from_env?}
        id={"#{@id_prefix}-clear-key"}
        name={"assistant[#{@clear_field}]"}
        label="Remove the stored key"
        checked={@form[@clear_field].value == "true"}
        class="mt-2"
      />
    </div>
    """
  end

  defp backend_status_text(:disabled), do: "Switched off"
  defp backend_status_text(:not_found), do: "Not found on this machine"
  defp backend_status_text(:no_key), do: "Needs an API key"
  defp backend_status_text(:no_model), do: "Needs a model"
  defp backend_status_text(nil), do: "Ready"

  defp api_key_field(id), do: @api_key_fields |> Map.fetch!(id) |> elem(0)
  defp api_key_clear_field(id), do: @api_key_fields |> Map.fetch!(id) |> elem(1)
  defp api_key_env_var(id), do: @api_key_fields |> Map.fetch!(id) |> elem(2)

  defp agent_reason_text(:not_on_path), do: "it is not on the proxy's PATH"
  defp agent_reason_text(:not_executable), do: "the file is not an executable program"
  defp agent_reason_text(:version_failed), do: "it did not report a version"
  defp agent_reason_text(_reason), do: "it could not be checked"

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

  # The shapes `ReactiveProxy.Email.OAuthToken.fetch/1` returns. The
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
  # host-list bookkeeping; match it structurally, like `ReactiveProxy.Email`.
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
