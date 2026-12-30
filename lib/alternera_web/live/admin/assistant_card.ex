defmodule AlterneraWeb.Admin.AssistantCard do
  @moduledoc """
  The installation's assistant settings (spec 057, C2; backends spec 059),
  over `Alternera.SystemSettings`: the installation switch, the
  conversation retention and the backends
  (`Alternera.Assistant.Backends`): per backend a switch and its status
  (`Backends.problem/1`; for the coding agent what detection found,
  `Alternera.Assistant.Availability`), the Anthropic model, effort, tool list and
  key, the OpenAI-compatible base URL, model, reasoning, tool list and key, and the
  default backend. All saved with one `SystemSettings.put_assistant/1`
  call, which gets the whole `backends` map (each backend's stored config
  with the form's fields put over it, so a key the form does not show
  survives). The switch is always editable: with no backend ready the
  assistant stays off however it is set, and the card says so.

  Rendered by two pages, always for a super admin:

    * Admin → Assistant, whose authorization boundary is
      `AdminLive.mount/3`. There the card is an always-open form that edits
      in place, laid out as the Email page: one `settings_section/1` for the
      assistant, one per backend and one for recording; each field a
      `setting_row/1` with one line of help and **More**, carrying the blue
      edge while it differs from what is stored
      (`AlterneraWeb.Components.SettingRow`). A switched-off backend
      shows its header and switch only: its fields stay in the form, hidden,
      so a save keeps them. The settings most leave alone sit in a
      `settings_fold/1` (**Advanced**) that starts open when one of them is
      set or refused. The save bar
      (`AlterneraWeb.Components.SaveBar`) counts, saves and discards,
      and `AdminLive` is told the count (`{:admin_page_dirty, count}`) so its
      side navigation asks before leaving. A typed key counts as a change,
      though it is kept out of the form (see "The API keys").
    * The tenant page's Assistant card, its Assistant group's Settings
      entry (`AlterneraWeb.TenantShow.AssistantSection`), on an
      installation without `:multi_user` (the Free edition), where that
      page is the only one its one user reaches; the section renders it
      only for a super admin. It edits in place there too, and reports its
      count to the tenant page (`{:settings_tab_notify, {:dirty, count}}`),
      whose side navigation asks the same question.

  `multi_user?` decides what the card says. With it, the switch is an
  installation-wide permission ("Allow the assistant on this
  installation": each tenant has its own switch and its own users rule,
  `Alternera.Assistant.TenantConfig`), and each backend has **Share
  with every tenant** (`backends[id]["shared"]`, `Backends.shared?/1`): a
  super admin may always run on the installation's backends, anyone else
  only on a shared one. Without it there is one user, so the switch reads
  "Turn on the assistant" and the share boxes are not rendered; a save then
  leaves each stored `"shared"` as it is (the field is only written when its
  hidden input arrived).

  ## The API keys

  Never in the form or rendered: each input sits in a `phx-update="ignore"`
  wrapper whose id carries `@assistant_form_version` (bumped by a save and
  by **Discard**). What is typed is kept until then behind a function in
  `@typed_api_keys`, out of an inspect's sight, for **Fetch models**, which
  asks the provider with the form as it stands
  (`Backends.fetch_models/3`). A blank key keeps the stored one, and **Remove the stored key** is the only way
  to clear it. A key set by the environment (`ASSISTANT_PROVIDER_API_KEY`,
  `ASSISTANT_CHAT_API_KEY`; the older `ASSISTANT_ANTHROPIC_API_KEY` and
  `ASSISTANT_OPENAI_API_KEY` are still read) wins over a stored one, and the card says so
  instead of offering the removal.

  **Record the assistant's model calls** (`record_tenant_id`) names the
  tenant whose conversations' API-backend calls go through the proxy and are
  recorded as that tenant's exchanges; unticked it saves `nil` (off). The
  field is always sent, since `put_assistant/1` keeps a stored value whose
  key is missing. The tenant select lists every tenant (the card is a super
  admin's) and, on the Free edition's tenant page, starts at that tenant.

  A component's own flash is dropped, so every message is a `notify_*`
  toast (its `push_event` half is what arrives).
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.NotificationHelpers

  import AlterneraWeb.Components.SettingRow, only: [setting_row: 1, settings_section: 1]
  import AlterneraWeb.Components.SaveBar, only: [save_bar: 1]

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Assistant.Access
  alias Alternera.Assistant.Availability
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.Folders
  alias Alternera.ErrorMessage
  alias Alternera.SystemSettings
  alias AlterneraWeb.Assistant.DataAccess

  # The installation's default reasoning level per API backend: the levels
  # the sidebar offers per conversation (`Backends.efforts/1`), after "the
  # model's default", which sends nothing. The OpenAI-compatible one goes
  # as `reasoning_effort` only when set, since some services refuse the
  # field; its "none" turns a thinking model's thinking off (Ollama honours
  # it, and ignores a `think` field there).
  @effort_options [{"", "The model's default"} | Backends.efforts("anthropic_api")]
  @reasoning_options [{"", "The model's default"} | Backends.efforts("openai_api")]

  # The tool list each API backend offers its model (`Backends.tool_profiles/1`):
  # the default (no value: compact on a local server), compact or every tool.
  @anthropic_tool_options Backends.tool_profiles("anthropic_api")
  @openai_tool_options Backends.tool_profiles("openai_api")

  # Backend id => {key form field, clear form field, its environment variable}
  @api_key_fields %{
    "anthropic_api" =>
      {"anthropic_api_key", "clear_anthropic_api_key", "ASSISTANT_PROVIDER_API_KEY"},
    "openai_api" => {"openai_api_key", "clear_openai_api_key", "ASSISTANT_CHAT_API_KEY"}
  }

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:assistant_form_version, 0)
     |> assign(:reported_dirty, 0)
     |> assign(:effort_options, @effort_options)
     |> assign(:reasoning_options, @reasoning_options)
     |> assign(:anthropic_tool_options, @anthropic_tool_options)
     |> assign(:openai_tool_options, @openai_tool_options)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:multi_user?, Map.get(assigns, :multi_user?, true))
      # The Free edition's tenant page passes its tenant: this card is then
      # the one Assistant card and holds that tenant's data access too.
      |> assign(:tenant, Map.get(assigns, :tenant))
      # Where the unsaved count goes: the tenant page or Admin.
      |> assign(:tenant_page?, Map.has_key?(assigns, :tenant))
      |> assign(:leave_to, assigns[:leave_to])

    socket =
      if socket.assigns.initialized do
        socket
      else
        socket
        |> assign(:initialized, true)
        |> load_assistant()
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("validate_assistant", %{"assistant" => params}, socket) do
    {:noreply,
     socket
     |> keep_typed_keys(params)
     |> assign_assistant_form(params, assistant_errors(params))
     |> report_dirty()}
  end

  # Fills a backend's "Models users may pick" from its provider's list, in
  # the form only: nothing is saved until Save. The provider is asked with
  # the form as it stands, a key typed in and not yet saved included.
  def handle_event("fetch_models", %{"backend" => backend}, socket)
      when backend in ["claude_code", "anthropic_api", "openai_api"] do
    user_id = socket.assigns.current_user.id

    case Backends.fetch_models(backend, :installation, unsaved_backends(socket)) do
      {:ok, []} ->
        Logger.warning("[Admin.AssistantCard] #{backend} model list was empty (#{user_id})")
        {:noreply, notify_error(socket, "The provider listed no models.")}

      {:ok, models} ->
        Logger.info(
          "[Admin.AssistantCard] #{length(models)} #{backend} models fetched by #{user_id}"
        )

        params =
          Map.put(
            socket.assigns.assistant_form.params,
            "#{backend}_models",
            Enum.join(models, ", ")
          )

        {:noreply,
         socket
         |> assign_assistant_form(params, socket.assigns.assistant_errors)
         |> report_dirty()
         |> notify_success(
           "#{length(models)} models filled in. Remove the ones not to offer, then Save."
         )}

      {:error, reason} ->
        Logger.warning(
          "[Admin.AssistantCard] #{backend} models not fetched for #{user_id}: #{inspect(reason)}"
        )

        {:noreply, notify_error(socket, "Models not fetched: " <> fetch_error(reason))}
    end
  end

  def handle_event("redetect_agent", _params, socket) do
    detection = Availability.redetect()

    Logger.info(
      "[Admin.AssistantCard] coding agent detected again by #{socket.assigns.current_user.id}: " <>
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

  # Discard in the save bar puts back the saved settings: the form, its
  # errors, and the key inputs, which keep what was typed themselves until
  # the version bump replaces them.
  def handle_event("discard_assistant", _params, socket) do
    {:noreply,
     socket
     |> load_assistant()
     |> update(:assistant_form_version, &(&1 + 1))
     |> report_dirty()}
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

        case save(socket, params) do
          {:ok, socket} ->
            Logger.info("[Admin.AssistantCard] assistant settings saved by #{user_id}")

            if path_changed? do
              Logger.info(
                "[Admin.AssistantCard] coding agent path set by #{user_id}: " <>
                  inspect(trimmed(params["claude_code_executable"]))
              )

              Availability.redetect()
            end

            {:noreply,
             socket
             |> load_assistant()
             |> update(:assistant_form_version, &(&1 + 1))
             |> report_dirty()
             |> notify_success("Assistant settings saved")}

          {:error, error} ->
            Logger.error(
              "[Admin.AssistantCard] assistant settings not saved for #{user_id}: #{inspect(error)}"
            )

            {:noreply,
             socket
             |> assign_assistant_form(params, %{})
             |> notify_error("Assistant settings were not saved: " <> ErrorMessage.human(error))}
        end

      errors ->
        Logger.warning(
          "[Admin.AssistantCard] assistant settings rejected for #{user_id}: #{inspect(errors)}"
        )

        {:noreply,
         socket
         |> assign_assistant_form(params, errors)
         |> notify_error("Assistant settings were not saved — check the marked fields")}
    end
  end

  # The tenant's data access (Free edition only), then the installation's
  # settings; `{:ok, socket}` with the tenant as saved, or the first error.
  defp save(socket, params) do
    with {:ok, socket} <- save_data_access(socket, params["assistant_data_access"]),
         {:ok, _settings} <- SystemSettings.put_assistant(put_assistant_params(params)) do
      {:ok, socket}
    end
  end

  defp save_data_access(%{assigns: %{tenant: nil}} = socket, _value), do: {:ok, socket}

  defp save_data_access(socket, value) do
    with {:ok, tenant} <-
           DataAccess.save(socket.assigns.tenant, value, socket.assigns.current_user),
         do: {:ok, assign(socket, :tenant, tenant)}
  end

  defp load_assistant(socket) do
    saved = SystemSettings.assistant()
    anthropic = Map.get(saved.backends, "anthropic_api") || %{}
    openai = Map.get(saved.backends, "openai_api") || %{}
    claude = Map.get(saved.backends, "claude_code") || %{}

    shared =
      Map.new(Backends.ids(), &{"#{&1}_shared", to_string(Backends.shared?(&1))})
      |> Map.merge(
        Map.new(Backends.ids(), &{"#{&1}_suggest_next", to_string(Backends.suggest_next?(&1))})
      )

    default_record_tenant_id = (socket.assigns.tenant && socket.assigns.tenant.id) || ""

    tenant_options = record_tenant_options()

    socket
    |> assign(:assistant_saved, saved)
    |> assign(:typed_api_keys, fn -> %{} end)
    |> assign(:record_tenant_options, tenant_options)
    |> assign(
      :own_backend_tenants,
      Map.new(Map.keys(@api_key_fields), &{&1, Access.tenants_on_own_backend(&1, tenant_options)})
    )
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
    |> assign(:assistant_saved_params, nil)
    |> assign_assistant_form(
      Map.merge(shared, %{
        "enabled" => to_string(saved.enabled),
        "retention_days" => to_string(saved.retention_days),
        "assistant_data_access" =>
          DataAccess.value(socket.assigns.tenant && socket.assigns.tenant.assistant_data_access),
        "default_backend" => saved.default_backend,
        "record" => to_string(saved.record_tenant_id != nil),
        "record_tenant_id" => saved.record_tenant_id || default_record_tenant_id,
        "claude_code_enabled" => to_string(Backends.enabled?("claude_code")),
        "claude_code_executable" => string_value(claude["executable"]),
        "claude_code_working_dir" => string_value(claude["working_dir"]),
        "claude_code_extra_dirs" =>
          claude["extra_dirs"] |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.join("\n"),
        "claude_code_models" => Enum.join(Backends.models("claude_code"), ", "),
        "anthropic_api_models" => Enum.join(Backends.models("anthropic_api"), ", "),
        "openai_api_models" => Enum.join(Backends.models("openai_api"), ", "),
        "claude_code_image_models" => Backends.attachment_models_text("claude_code", :image),
        "claude_code_pdf_models" => Backends.attachment_models_text("claude_code", :pdf),
        "anthropic_api_image_models" => Backends.attachment_models_text("anthropic_api", :image),
        "anthropic_api_pdf_models" => Backends.attachment_models_text("anthropic_api", :pdf),
        "openai_api_image_models" => Backends.attachment_models_text("openai_api", :image),
        "openai_api_pdf_models" => Backends.attachment_models_text("openai_api", :pdf),
        "anthropic_api_enabled" => to_string(Backends.enabled?("anthropic_api")),
        "anthropic_api_model" => string_value(anthropic["model"]),
        "anthropic_api_effort" => string_value(anthropic["effort"]),
        "anthropic_api_tools" => string_value(anthropic["tools"]),
        "anthropic_api_prompt_caching" => to_string(anthropic["prompt_caching"] != false),
        "openai_api_enabled" => to_string(Backends.enabled?("openai_api")),
        "openai_api_base_url" => string_value(openai["base_url"]),
        "openai_api_model" => string_value(openai["model"]),
        "openai_api_effort" => string_value(openai["effort"]),
        "openai_api_tools" => string_value(openai["tools"]),
        "openai_api_context_window" => context_window_value(openai["context_window"]),
        "clear_anthropic_api_key" => "false",
        "clear_openai_api_key" => "false"
      }),
      %{}
    )
  end

  # The keys typed in and not saved yet, for Fetch models. They stay out of
  # the form (see assign_assistant_form/3) and sit behind a function, so
  # that an inspect of the assigns, as a crash report prints them, does not
  # show them. Save and Discard reload and forget them.
  defp keep_typed_keys(socket, params) do
    keys = Map.new(@api_key_fields, fn {id, {field, _clear, _env}} -> {id, params[field]} end)
    assign(socket, :typed_api_keys, fn -> keys end)
  end

  # The form's unsaved key and address per API backend, for
  # `Backends.fetch_models/3`.
  defp unsaved_backends(socket) do
    params = socket.assigns.assistant_form.params
    typed = socket.assigns.typed_api_keys.()

    %{
      "anthropic_api" => %{
        api_key: typed["anthropic_api"],
        clear_api_key: params["clear_anthropic_api_key"] == "true"
      },
      "openai_api" => %{
        api_key: typed["openai_api"],
        clear_api_key: params["clear_openai_api_key"] == "true",
        base_url: params["openai_api_base_url"]
      }
    }
  end

  # The typed keys never reach the form: their inputs keep what was typed
  # themselves (phx-update="ignore").
  defp assign_assistant_form(socket, params, errors) do
    params = Map.drop(params, ["anthropic_api_key", "openai_api_key"])
    # The first form after a load is the stored settings.
    saved = socket.assigns[:assistant_saved_params] || params

    socket
    |> assign(:assistant_saved_params, saved)
    |> assign(:assistant_form, to_form(params, as: :assistant))
    |> assign(:assistant_errors, errors)
    |> assign(:assistant_changed, changed_fields(params, saved) ++ typed_key_fields(socket))
  end

  # A key typed in is a change of its own: without it a new key on a
  # backend that is already on would leave Save disabled.
  defp typed_key_fields(socket),
    do: for(id <- Backends.typed_keys(socket.assigns.typed_api_keys.()), do: id <> "_key")

  # The form fields that differ from the stored settings. A backend's switch
  # is a checkbox without a hidden "false", so its absence means off; any
  # other field the form does not post (a share box without `:multi_user`,
  # the data access off the tenant page) is not on screen and not compared.
  defp changed_fields(params, saved) do
    for {key, stored} <- saved,
        value = posted_value(params, key),
        value != nil and String.trim(value) != String.trim(stored),
        do: key
  end

  defp posted_value(params, key) do
    case Map.fetch(params, key) do
      {:ok, value} when is_binary(value) -> value
      {:ok, _other} -> nil
      :error -> if String.ends_with?(key, "_enabled"), do: "false"
    end
  end

  # The page asks before leaving while this is above zero: `AdminLive`, or
  # on the Free edition's tenant page `TenantShowLive`.
  defp report_dirty(socket) do
    count = length(socket.assigns.assistant_changed)

    if count != socket.assigns.reported_dirty do
      message =
        if socket.assigns.tenant_page?,
          do: {:settings_tab_notify, {:dirty, count}},
          else: {:admin_page_dirty, count}

      send(self(), message)
      assign(socket, :reported_dirty, count)
    else
      socket
    end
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
    |> put_folder_errors(params)
    |> put_error_if(
      Map.has_key?(params, "assistant_data_access") and
        DataAccess.level(params["assistant_data_access"]) == nil,
      :assistant_data_access,
      "is not a known choice"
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
    |> put_error_if(
      Backends.parse_context_window(params["openai_api_context_window"]) == :error,
      :openai_api_context_window,
      "must be a whole number of tokens from 2,048 to 10,000,000"
    )
    |> put_error_if(
      Map.has_key?(params, "anthropic_api_tools") and
        params["anthropic_api_tools"] not in Enum.map(@anthropic_tool_options, &elem(&1, 0)),
      :anthropic_api_tools,
      "is not a known tool list"
    )
    |> put_error_if(
      Map.has_key?(params, "openai_api_tools") and
        params["openai_api_tools"] not in Enum.map(@openai_tool_options, &elem(&1, 0)),
      :openai_api_tools,
      "is not a known tool list"
    )
    |> put_error_if(
      params["record"] == "true" and blank_to_nil(params["record_tenant_id"]) == nil,
      :record_tenant_id,
      "choose the tenant whose conversations are recorded"
    )
  end

  # The switch as the form sends it: the box's "true" or its hidden
  # "false"; a submit without the field keeps what is stored.
  defp prompt_caching("true"), do: %{"prompt_caching" => true}
  defp prompt_caching("false"), do: %{"prompt_caching" => false}
  defp prompt_caching(_value), do: %{}

  # The window as the form shows it, and as it is stored: tokens or nil.
  defp context_window_value(tokens) when is_integer(tokens), do: Integer.to_string(tokens)
  defp context_window_value(_tokens), do: ""

  defp context_window(value) do
    {:ok, tokens} = Backends.parse_context_window(value)
    tokens
  end

  # Every tenant as {id, name}, by name: the card is only rendered for a
  # super admin, so the read is not authorized per tenant.
  defp record_tenant_options do
    case Ash.read(Tenant, authorize?: false) do
      {:ok, tenants} ->
        tenants
        |> Enum.sort_by(&String.downcase(&1.name || ""))
        |> Enum.map(&{&1.id, &1.name})

      {:error, error} ->
        Logger.error(
          "[Admin.AssistantCard] tenants not read for the record select: #{inspect(error)}"
        )

        []
    end
  end

  defp blank_to_nil(value) do
    case trimmed(value) do
      "" -> nil
      value -> value
    end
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
      |> put_backend(
        "anthropic_api",
        shared_config(
          params,
          "anthropic_api",
          Map.merge(
            %{
              "enabled" => params["anthropic_api_enabled"] == "true",
              "model" => trimmed(params["anthropic_api_model"]),
              "effort" => trimmed(params["anthropic_api_effort"]),
              "tools" => trimmed(params["anthropic_api_tools"]),
              "models" => model_list(params["anthropic_api_models"])
            }
            |> Map.merge(Backends.attachment_params(params, "anthropic_api"))
            |> Map.merge(Backends.suggest_next_params(params, "anthropic_api")),
            prompt_caching(params["anthropic_api_prompt_caching"])
          )
        )
      )
      |> put_backend(
        "openai_api",
        shared_config(
          params,
          "openai_api",
          %{
            "enabled" => params["openai_api_enabled"] == "true",
            "base_url" => trimmed(params["openai_api_base_url"]),
            "model" => trimmed(params["openai_api_model"]),
            "effort" => trimmed(params["openai_api_effort"]),
            "tools" => trimmed(params["openai_api_tools"]),
            "context_window" => context_window(params["openai_api_context_window"]),
            "models" => model_list(params["openai_api_models"])
          }
          |> Map.merge(Backends.attachment_params(params, "openai_api"))
          |> Map.merge(Backends.suggest_next_params(params, "openai_api"))
        )
      )

    base = %{
      retention_days: days,
      backends: backends,
      default_backend: params["default_backend"] || "claude_code",
      # Always sent: a missing key would keep the stored tenant.
      record_tenant_id:
        if(params["record"] == "true", do: blank_to_nil(params["record_tenant_id"]), else: nil),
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

  # The working folder and extra folders as the form has them, tidied.
  defp folders(params) do
    Folders.normalize(
      {params["claude_code_working_dir"],
       String.split(params["claude_code_extra_dirs"] || "", ["\r\n", "\n"])}
    )
  end

  # Each folder must be usable on this machine; the messages name the path,
  # so the form shows which of several extra folders is wrong. Extra folders
  # without a working folder are refused: they are added to it.
  defp put_folder_errors(errors, params) do
    {working_dir, extra_dirs} = folders(params)

    errors
    |> put_folder_error(:claude_code_working_dir, List.wrap(working_dir))
    |> put_folder_error(:claude_code_extra_dirs, extra_dirs)
    |> put_error_if(
      working_dir == nil and extra_dirs != [],
      :claude_code_extra_dirs,
      "need a working folder above"
    )
  end

  defp put_folder_error(errors, field, paths) do
    case for(path <- paths, problem = Folders.problem(path), do: "#{path}: #{problem}") do
      [] ->
        errors

      messages ->
        Logger.warning("[Admin.AssistantCard] refused folders for #{field}: #{inspect(messages)}")
        Map.put_new(errors, field, Enum.join(messages, "; "))
    end
  end

  # The path is left as stored when the field was not sent (the
  # configuration's path is in force and the field is disabled).
  defp claude_code_config(params) do
    {working_dir, extra_dirs} = folders(params)

    config =
      shared_config(params, "claude_code", %{
        "enabled" => params["claude_code_enabled"] == "true",
        "models" => model_list(params["claude_code_models"]),
        "working_dir" => working_dir,
        "extra_dirs" => extra_dirs
      })
      |> Map.merge(Backends.attachment_params(params, "claude_code"))
      |> Map.merge(Backends.suggest_next_params(params, "claude_code"))

    case Map.fetch(params, "claude_code_executable") do
      {:ok, path} -> Map.put(config, "executable", trimmed(path))
      :error -> config
    end
  end

  # "Share with every tenant" is rendered only with `:multi_user`; its
  # hidden "false" input makes the field arrive whenever the box is on the
  # page, so a save without it keeps the stored value.
  defp shared_config(params, id, config) do
    case Map.fetch(params, "#{id}_shared") do
      {:ok, value} -> Map.put(config, "shared", value == "true")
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
  defp fetch_error({:too_large, _bytes}), do: "the provider's list is too long to read"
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

  # The project's own fields (`alternera_input`, `alternera_select`,
  # `alternera_checkbox`), as the Email card uses. Each sits in a
  # `<id>-wrap` element, which holds its error line.
  attr :id, :string, required: true
  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :placeholder, :string, default: nil
  attr :error, :string, default: nil
  attr :help, :string, default: nil
  attr :disabled, :boolean, default: false

  @doc false
  def assistant_text_field(assigns) do
    ~H"""
    <div id={"#{@id}-wrap"}>
      <.alternera_input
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
  attr :prompt, :string, default: nil

  @doc false
  def assistant_select_field(assigns) do
    ~H"""
    <div id={"#{@id}-wrap"}>
      <.alternera_select
        id={@id}
        name={@field.name}
        label={@label}
        value={@field.value}
        options={@options}
        prompt={@prompt}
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
  attr :own_tenants, :list, default: [], doc: "the tenants on their own key, `{id, name}`"

  defp assistant_key_field(assigns) do
    assigns =
      assigns
      |> assign(:key_field, api_key_field(assigns.backend))
      |> assign(:clear_field, api_key_clear_field(assigns.backend))
      |> assign(:env_var, api_key_env_var(assigns.backend))

    ~H"""
    <div>
      <div id={"#{@id_prefix}-key-wrap-#{@version}"} phx-update="ignore">
        <.alternera_input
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
      <.alternera_checkbox
        :if={@stored? and not @from_env?}
        id={"#{@id_prefix}-clear-key"}
        name={"assistant[#{@clear_field}]"}
        label="Remove the stored key"
        checked={@form[@clear_field].value == "true"}
        class="mt-2"
      />
      <.callout
        :if={@own_tenants != []}
        id={"#{@id_prefix}-own-tenants"}
        kind={:info}
        size={:sm}
        class="mt-3"
      >
        <%= for {{tenant_id, name}, index} <- Enum.with_index(@own_tenants) do %>
          {list_separator(index, length(@own_tenants))}<.link
            navigate={~p"/tenants/#{tenant_id}?tenants_tab=assistant"}
            class="font-medium underline"
          >{name}</.link>
        <% end %>
        {if length(@own_tenants) == 1, do: "uses its", else: "use their"} own key and settings for this backend, so the key here is not used there.
      </.callout>
    </div>
    """
  end

  # The words before the `index`th of `count` names: "", ", " or " and ".
  defp list_separator(0, _count), do: ""
  defp list_separator(index, count) when index == count - 1, do: " and "
  defp list_separator(_index, _count), do: ", "

  @doc """
  What a backend is, in one line under its name: what it calls and what it
  needs. The tenant page's card says the same of its own API backends.
  """
  @spec backend_description(String.t()) :: String.t()
  def backend_description("claude_code"),
    do:
      "Runs the coding agent installed on this machine, signed in with its own login. No API key needed."

  def backend_description("anthropic_api"),
    do: "Calls Anthropic's API directly, with an Anthropic API key."

  def backend_description("openai_api"),
    do:
      "Calls OpenAI, or any service that speaks the same protocol: a company gateway, or a model server on this machine."

  @doc "What a backend's Advanced fold holds, beside its label."
  @spec advanced_summary(String.t()) :: String.t()
  def advanced_summary("claude_code"), do: "program path"
  def advanced_summary("anthropic_api"), do: "tools, prompt caching"
  def advanced_summary("openai_api"), do: "tools, context window"

  # The Advanced fold starts open when something in it is set or refused,
  # so a value that is not the default never hides.
  defp advanced_open?(id, form, errors) do
    fields =
      case id do
        "claude_code" -> [:claude_code_executable]
        "anthropic_api" -> [:anthropic_api_tools]
        "openai_api" -> [:openai_api_tools, :openai_api_context_window]
      end

    Enum.any?(fields, &(present_value?(form[&1].value) or errors[&1] != nil)) or
      (id == "anthropic_api" and form[:anthropic_api_prompt_caching].value == "false")
  end

  defp present_value?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_value?(_value), do: false

  # A backend's status, in words.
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
end
