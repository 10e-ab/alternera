defmodule AlterneraWeb.TenantShow.AssistantSection do
  @moduledoc """
  The tenant page's **Assistant** card: this tenant's assistant settings
  (`Alternera.Assistant.TenantConfig`), the Settings entry of the
  page's Assistant group, which the page shows while the `:assistant`
  licensing gate is on (`Assistant.Availability.licensed?/0`). The group's
  other entries are `ConventionsSection`, `ContextSection` and
  `RecipesSection`.

  It holds the tenant's switch, whether the Text layouts (pipelines and tests)
  offer Suggest (`pipeline_suggestions`, `Assistant.Completion`), which
  groups of card tools members may let run without a permission card
  (`auto_approve`, `Assistant.AutoApprove`), who may
  use it (the `users` rule, shown
  only with the `:multi_user` gate: without it there is one user), the
  backends the installation shares with tenants (`Backends.usable/0` and
  `Backends.shared?/1`, read-only), the tenant's own Anthropic and
  OpenAI-compatible API backends, the tenant's default backend, and what
  the assistant may read of the tenant's recorded traffic. Who may run on
  which backend is `Alternera.Assistant.Access`. The last is the
  tenant's own `assistant_data_access` (a masking-group field of
  `Accounts.Tenant`, saved through `:update_masking`, which refuses it to a
  conversation key); the rest are `TenantConfig`'s.

  For whoever may edit it the card is an always-open form that edits in
  place, laid out as Admin → Assistant (`AlterneraWeb.Admin.AssistantCard`):
  sections for the tenant's switches, the installation's shared backends
  and each own API backend, each field a `setting_row/1` that carries the
  blue edge while it differs from what is stored
  (`AlterneraWeb.Components.SettingRow`), a switched-off backend's
  fields hidden but posted, and **Advanced** folded. The save bar (`AlterneraWeb.Components.SaveBar`)
  counts, saves and discards, and the page is told the count
  (`{:dirty, count}`) so its side navigation asks before leaving. A typed
  key counts as a change, though it is kept out of the form (see "The API
  keys").

  A save stores the data access level (when it changed) and then one
  `TenantConfig.put/3` call, both acting as the current user, whose
  policies are the authorization: a tenant admin of this tenant, or a
  super admin with `:super_admin_bypass`. Anyone else reads the saved
  values. `put/3` drops the cached settings, so the sidebar sees the change
  on the next render.

  ## The API keys

  The rules of Admin → Assistant (`AlterneraWeb.Admin.AssistantCard`): a
  key is never in the form or rendered, and what is typed is kept for
  **Fetch models** behind a function in `@typed_api_keys`; each key input sits in a `phx-update="ignore"`
  wrapper whose id carries `@form_version`, which a save bumps for an empty
  input; a blank key keeps the stored one, and **Remove the stored key** is
  the only way to clear it.

  ## The OpenAI-compatible address

  `TenantConfig.put/3` refuses an address the reverse-upstream rules refuse
  as written (`{:error, {:base_url, reason}}`), shown under the field: a
  loopback or private address must first be allowed in the installation's
  allowed upstream addresses, and a link-local or metadata address never is.

  ## The installation's card in the Free edition

  Without `:multi_user` the one user is the super admin, and Admin → Assistant
  would hold nothing for them but the assistant's card
  (`AdminLive.system_only_offered?/1` no longer sends them there). For a
  super admin this section therefore renders
  `AlterneraWeb.Admin.AssistantCard` in place of its own card, passing
  the tenant: that is then the one Assistant card, and it saves the tenant's
  data access too (`AlterneraWeb.Assistant.DataAccess`). The tenant's
  own switch, backends and default are not shown, and `Access` ignores any
  the tenant had stored. Without a super admin (no such Free installation)
  the card renders with the same fields hidden.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.SettingRow,
    only: [setting_row: 1, settings_section: 1, chip_group: 1]

  import AlterneraWeb.Components.SaveBar, only: [save_bar: 1]

  require Logger

  alias Alternera.Assistant.Access
  alias Alternera.Assistant.AutoApprove
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.TenantConfig
  alias Alternera.ErrorMessage
  alias Alternera.SsrfAllowlist
  alias Alternera.SystemSettings
  alias AlterneraWeb.Assistant.DataAccess

  @users_options [
    {"Every member", "everyone"},
    {"Tenant admins only", "tenant_admins"},
    {"Tenant admins and chosen members", "chosen"}
  ]

  @users_values %{
    "everyone" => :everyone,
    "tenant_admins" => :tenant_admins,
    "chosen" => :chosen
  }

  # {label, value}, the shape `<.input type="select">` takes.
  @effort_options [
    {"The model's default", ""}
    | Enum.map(Backends.efforts("anthropic_api"), fn {value, label} -> {label, value} end)
  ]
  @reasoning_options [
    {"The model's default", ""}
    | Enum.map(Backends.efforts("openai_api"), fn {value, label} -> {label, value} end)
  ]
  # The tool list each API backend offers its model: the default (no value:
  # compact on a local server), compact or every tool.
  @tool_options %{
    "anthropic_api" =>
      Enum.map(Backends.tool_profiles("anthropic_api"), fn {value, label} -> {label, value} end),
    "openai_api" =>
      Enum.map(Backends.tool_profiles("openai_api"), fn {value, label} -> {label, value} end)
  }

  # Backend id => {key form field, clear form field}
  @key_fields %{
    "anthropic_api" => {"anthropic_api_key", "clear_anthropic_api_key"},
    "openai_api" => {"openai_api_key", "clear_openai_api_key"}
  }

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:form_version, 0)
     |> assign(:changed, [])
     |> assign(:saved_params, %{})
     |> assign(:reported_dirty, 0)
     |> assign(:leave_to, nil)
     |> assign(:tenant_id, nil)
     |> assign(:users_options, @users_options)
     |> assign(:data_access_options, DataAccess.options())
     |> assign(:effort_options, @effort_options)
     |> assign(:reasoning_options, @reasoning_options)
     |> assign(:tool_options, @tool_options)
     |> assign(:api_backends, TenantConfig.api_backends())}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:leave_to, assigns[:leave_to])

    socket =
      if socket.assigns.tenant_id == tenant.id do
        socket
      else
        socket
        |> assign(:tenant_id, tenant.id)
        |> assign(:can_edit?, can_edit?(current_user, assigns[:is_tenant_admin] == true))
        |> load()
        |> report_dirty()
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("discard", _params, socket) do
    {:noreply,
     socket
     |> update(:form_version, &(&1 + 1))
     |> load()
     |> report_dirty()}
  end

  def handle_event("validate", %{"tenant_assistant" => params}, socket) do
    {:noreply,
     socket
     |> keep_typed_keys(params)
     |> assign_form(params, field_errors(params, socket))
     |> report_dirty()}
  end

  # Fills a backend's model list from its provider, with the form as it
  # stands, a key typed in and not yet saved included; nothing is stored
  # until Save.
  def handle_event("fetch_models", %{"backend" => backend}, socket)
      when backend in ["anthropic_api", "openai_api"] do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case Backends.fetch_models(backend, {:tenant, tenant_id}, unsaved_backends(socket)) do
      {:ok, []} ->
        Logger.warning(
          "[TenantShow.AssistantSection] #{backend} model list of tenant #{tenant_id} was empty (#{user.id})"
        )

        notify_parent({:error, "The provider listed no models."})
        {:noreply, socket}

      {:ok, models} ->
        Logger.info(
          "[TenantShow.AssistantSection] #{length(models)} #{backend} models fetched for tenant #{tenant_id} by #{user.id}"
        )

        params = Map.put(socket.assigns.form.params, "#{backend}_models", Enum.join(models, ", "))

        notify_parent(
          {:success,
           "#{length(models)} models filled in. Remove the ones not to offer, then Save."}
        )

        {:noreply, socket |> assign_form(params, socket.assigns.errors) |> report_dirty()}

      {:error, reason} ->
        Logger.warning(
          "[TenantShow.AssistantSection] #{backend} models of tenant #{tenant_id} not fetched for #{user.id}: #{inspect(reason)}"
        )

        notify_parent({:error, "Models not fetched: " <> fetch_error(reason)})
        {:noreply, socket}
    end
  end

  def handle_event("save", %{"tenant_assistant" => params}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case field_errors(params, socket) do
      errors when errors == %{} ->
        case save(socket, params) do
          {:ok, socket} ->
            Logger.info(
              "[TenantShow.AssistantSection] assistant settings of tenant #{tenant_id} saved by #{user.id}"
            )

            notify_parent({:success, "Assistant settings saved"})

            {:noreply,
             socket
             |> update(:form_version, &(&1 + 1))
             |> load()
             |> report_dirty()}

          {:error, {:openai_api_key, :reenter}} ->
            # `TenantConfig.put/3` logged it.
            Logger.warning(
              "[TenantShow.AssistantSection] OpenAI-compatible key of tenant #{tenant_id} not moved to a new address for #{user.id}"
            )

            notify_parent({:error, "Assistant settings were not saved — check the marked fields"})

            {:noreply,
             assign_form(socket, params, %{
               openai_api_key:
                 "enter the key again, or remove it: a stored key is not sent to a new address"
             })}

          {:error, {:base_url, reason}} ->
            # `TenantConfig.put/3` logged it.
            Logger.warning(
              "[TenantShow.AssistantSection] base URL of tenant #{tenant_id} refused for #{user.id}: #{inspect(reason)}"
            )

            notify_parent({:error, "Assistant settings were not saved — check the marked fields"})

            {:noreply,
             assign_form(socket, params, %{openai_api_base_url: base_url_error(reason)})}

          {:error, error} ->
            Logger.error(
              "[TenantShow.AssistantSection] assistant settings of tenant #{tenant_id} not saved for #{user.id}: #{inspect(error)}"
            )

            notify_parent(
              {:error, "Assistant settings were not saved: " <> ErrorMessage.human(error)}
            )

            {:noreply, assign_form(socket, params, %{})}
        end

      errors ->
        Logger.warning(
          "[TenantShow.AssistantSection] assistant settings of tenant #{tenant_id} rejected for #{user.id}: #{inspect(errors)}"
        )

        notify_parent({:error, "Assistant settings were not saved — check the marked fields"})
        {:noreply, assign_form(socket, params, errors)}
    end
  end

  @doc "The tenant's own backends, by id."
  @spec api_backends() :: [String.t()]
  def api_backends, do: TenantConfig.api_backends()

  @doc """
  The stored settings by form field, for the tenant page's Find a setting.
  A key is only ever "stored" or "none".
  """
  @spec stored_values(Alternera.Accounts.Tenant.t()) :: map()
  def stored_values(tenant) do
    config = TenantConfig.get(tenant.id)

    keys =
      Map.new(api_backends(), fn id ->
        {id <> "_key", if(key_set?(config, id), do: "stored", else: "none")}
      end)

    config |> form_params(tenant) |> Map.merge(keys)
  end

  ## State

  defp load(socket) do
    tenant_id = socket.assigns.tenant_id
    config = TenantConfig.get(tenant_id)
    multi_user? = Alternera.Licensing.feature_enabled?(:multi_user)
    user = socket.assigns.current_user

    socket
    |> assign(:config, config)
    |> assign(:multi_user?, multi_user?)
    |> assign(:multi_tenant?, Alternera.Licensing.feature_enabled?(:multi_tenant))
    |> assign(:installation_on?, SystemSettings.assistant_enabled?())
    |> assign(:installation_card?, not multi_user? and user.is_super_admin == true)
    |> assign(:shared_backends, Enum.filter(Backends.usable(), &Backends.shared?/1))
    |> assign(
      :problems,
      Map.new(TenantConfig.api_backends(), &{&1, Access.tenant_problem(tenant_id, &1)})
    )
    |> assign(:default_options, default_options(tenant_id, user, multi_user?))
    |> assign(:auto_approve_options, auto_approve_options())
    |> assign(:saved_params, form_params(config, socket.assigns.tenant))
    |> assign(:typed_api_keys, fn -> %{} end)
    |> then(&assign_form(&1, &1.assigns.saved_params, %{}))
  end

  # The keys typed in and not saved yet, for Fetch models. They stay out of
  # the form (see assign_form/3) and sit behind a function, so that an
  # inspect of the assigns, as a crash report prints them, does not show
  # them. Save and Discard reload and forget them.
  defp keep_typed_keys(socket, params) do
    keys = Map.new(@key_fields, fn {id, {field, _clear}} -> {id, params[field]} end)
    assign(socket, :typed_api_keys, fn -> keys end)
  end

  # The form's unsaved key and address per API backend, for
  # `Backends.fetch_models/3`.
  defp unsaved_backends(socket) do
    params = socket.assigns.form.params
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
  defp assign_form(socket, params, errors) do
    params = Map.drop(params, ["anthropic_api_key", "openai_api_key"])

    form_errors = Enum.map(errors, fn {field, message} -> {field, {message, []}} end)

    socket
    |> assign(:form, to_form(params, as: :tenant_assistant, errors: form_errors))
    |> assign(:errors, errors)
    |> assign(
      :changed,
      changed_fields(params, socket.assigns.saved_params) ++ typed_key_fields(socket)
    )
  end

  # A key typed in is a change of its own: without it a new key on a
  # backend that is already on would leave Save disabled.
  defp typed_key_fields(socket),
    do: for(id <- Backends.typed_keys(socket.assigns.typed_api_keys.()), do: id <> "_key")

  # The form fields that differ from the stored settings. A field the form
  # does not post (the users rule and the backends without `:multi_user`) is
  # not on screen and not compared.
  defp changed_fields(params, saved) do
    for {key, stored} <- saved, value = params[key], differs?(value, stored), do: key
  end

  # A chip group posts a list (with a hidden "" first); its order is not a
  # change.
  defp differs?(value, stored) when is_list(value) and is_list(stored),
    do: AutoApprove.clean(value) != AutoApprove.clean(stored)

  defp differs?(value, stored) when is_binary(value) and is_binary(stored),
    do: String.trim(value) != String.trim(stored)

  defp differs?(_value, _stored), do: false

  # What one of the tenant's own backends is, under its name.
  defp own_backend_description("anthropic_api"),
    do:
      "Calls Anthropic's API with this tenant's own key, for every member who may use the assistant here."

  defp own_backend_description("openai_api"),
    do:
      "Calls OpenAI, or any service that speaks the same protocol, with this tenant's own settings, for every member who may use the assistant here."

  # The Advanced fold starts open when something in it is set or refused,
  # so a value that is not the default never hides.
  defp advanced_open?(id, form, errors) do
    fields = [:"#{id}_tools", :"#{id}_context_window"]

    Enum.any?(fields, fn field ->
      (is_binary(form[field].value) and String.trim(form[field].value) != "") or
        errors[field] != nil
    end) or form[:"#{id}_prompt_caching"].value in [false, "false"]
  end

  # The page asks before leaving while this is above zero.
  defp report_dirty(socket) do
    count = length(socket.assigns.changed)

    if count != socket.assigns.reported_dirty do
      notify_parent({:dirty, count})
      assign(socket, :reported_dirty, count)
    else
      socket
    end
  end

  defp form_params(config, tenant) do
    anthropic = Map.get(config.backends, "anthropic_api") || %{}
    openai = Map.get(config.backends, "openai_api") || %{}

    %{
      "enabled" => to_string(config.enabled),
      "pipeline_suggestions" => to_string(config.pipeline_suggestions),
      "auto_approve" => Enum.map(config.auto_approve, &Atom.to_string/1),
      "users" => to_string(config.users),
      "default_backend" => config.default_backend || "",
      "anthropic_api_enabled" => to_string(anthropic["enabled"] == true),
      "anthropic_api_model" => string_value(anthropic["model"]),
      "anthropic_api_models" => Enum.join(model_values(anthropic["models"]), ", "),
      "anthropic_api_effort" => string_value(anthropic["effort"]),
      "anthropic_api_tools" => string_value(anthropic["tools"]),
      "anthropic_api_prompt_caching" => to_string(anthropic["prompt_caching"] != false),
      "anthropic_api_suggest_next" =>
        to_string(Backends.suggest_next?("anthropic_api", {:tenant, tenant.id})),
      "openai_api_suggest_next" =>
        to_string(Backends.suggest_next?("openai_api", {:tenant, tenant.id})),
      "openai_api_enabled" => to_string(openai["enabled"] == true),
      "openai_api_base_url" => string_value(openai["base_url"]),
      "openai_api_model" => string_value(openai["model"]),
      "openai_api_models" => Enum.join(model_values(openai["models"]), ", "),
      "anthropic_api_image_models" =>
        Backends.attachment_models_text("anthropic_api", :image, {:tenant, tenant.id}),
      "anthropic_api_pdf_models" =>
        Backends.attachment_models_text("anthropic_api", :pdf, {:tenant, tenant.id}),
      "openai_api_image_models" =>
        Backends.attachment_models_text("openai_api", :image, {:tenant, tenant.id}),
      "openai_api_pdf_models" =>
        Backends.attachment_models_text("openai_api", :pdf, {:tenant, tenant.id}),
      "openai_api_effort" => string_value(openai["effort"]),
      "openai_api_tools" => string_value(openai["tools"]),
      "openai_api_context_window" => context_window_value(openai["context_window"]),
      "assistant_data_access" => DataAccess.value(tenant.assistant_data_access),
      "clear_anthropic_api_key" => "false",
      "clear_openai_api_key" => "false"
    }
  end

  # The backends a new conversation in this tenant may default to: those
  # `Access` offers a member who is not a super admin, or, without
  # `:multi_user`, those it offers the one user, the super admin. The saved
  # default stays listed while it is not among them.
  defp default_options(tenant_id, user, multi_user?) do
    offered =
      if multi_user?,
        do: Access.member_backends(tenant_id),
        else: Access.usable(user, tenant_id)

    saved = TenantConfig.get(tenant_id).default_backend

    ids =
      if saved in Backends.ids() and saved not in offered, do: offered ++ [saved], else: offered

    installation = SystemSettings.assistant().default_backend

    [
      {"Installation default (#{Backends.label(installation)})", ""}
      | Enum.map(ids, &{Backends.label(&1), &1})
    ]
  end

  # `is_tenant_admin` is the tenant page's answer, from its mount's
  # memberships.
  defp can_edit?(user, tenant_admin?) do
    tenant_admin? or
      (user.is_super_admin == true and
         Alternera.Licensing.feature_enabled?(:super_admin_bypass))
  end

  ## Save

  defp field_errors(params, socket) do
    default_values = Enum.map(socket.assigns.default_options, &elem(&1, 1))

    %{}
    |> put_base_url_error(params["openai_api_base_url"])
    |> put_error_if(
      Backends.parse_context_window(params["openai_api_context_window"]) == :error,
      :openai_api_context_window,
      "must be a whole number of tokens from 2,048 to 10,000,000"
    )
    |> put_error_if(
      Map.has_key?(params, "assistant_data_access") and
        DataAccess.level(params["assistant_data_access"]) == nil,
      :assistant_data_access,
      "is not a known choice"
    )
    |> put_error_if(
      Map.has_key?(params, "users") and not Map.has_key?(@users_values, params["users"]),
      :users,
      "is not a known choice"
    )
    |> put_error_if(
      Map.has_key?(params, "default_backend") and params["default_backend"] not in default_values,
      :default_backend,
      "is not a backend this tenant offers"
    )
    |> put_error_if(
      Map.has_key?(params, "anthropic_api_effort") and
        params["anthropic_api_effort"] not in Enum.map(@effort_options, &elem(&1, 1)),
      :anthropic_api_effort,
      "is not a known effort"
    )
    |> put_error_if(
      Map.has_key?(params, "openai_api_effort") and
        params["openai_api_effort"] not in Enum.map(@reasoning_options, &elem(&1, 1)),
      :openai_api_effort,
      "is not a known reasoning setting"
    )
    |> put_error_if(
      Map.has_key?(params, "anthropic_api_tools") and
        params["anthropic_api_tools"] not in Enum.map(
          @tool_options["anthropic_api"],
          &elem(&1, 1)
        ),
      :anthropic_api_tools,
      "is not a known tool list"
    )
    |> put_error_if(
      Map.has_key?(params, "openai_api_tools") and
        params["openai_api_tools"] not in Enum.map(@tool_options["openai_api"], &elem(&1, 1)),
      :openai_api_tools,
      "is not a known tool list"
    )
  end

  # The rule `TenantConfig.put/3` applies on save, shown while typing.
  defp put_base_url_error(errors, url) do
    case TenantConfig.check_base_url(url) do
      :ok ->
        errors

      {:error, {:base_url, reason}} ->
        Map.put(errors, :openai_api_base_url, base_url_error(reason))
    end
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

  defp put_error_if(errors, true, field, message), do: Map.put(errors, field, message)
  defp put_error_if(errors, false, _field, _message), do: errors

  # The data access level, then the assistant settings; `{:ok, socket}` with
  # the tenant as saved, or the first error.
  defp save(socket, params) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    with {:ok, socket} <- save_data_access(socket, params["assistant_data_access"]),
         {:ok, _settings} <- TenantConfig.put(tenant_id, put_params(params, socket), user) do
      {:ok, socket}
    end
  end

  # The tenant's own attribute, saved before the rest when it changed
  # (`DataAccess.save/3`).
  defp save_data_access(socket, value) do
    %{tenant: tenant, current_user: user} = socket.assigns

    with {:ok, tenant} <- DataAccess.save(tenant, value, user),
         do: {:ok, assign(socket, :tenant, tenant)}
  end

  # Every field on the page in one call. `backends` replaces the stored
  # map, so each backend's stored config is the base the form's fields go
  # over. The users rule, the tenant's own backends and its default are on
  # the page only with `:multi_user`; without it they are left out, so the
  # stored values stay (`Access` ignores them there).
  defp put_params(params, %{assigns: %{multi_user?: false}}),
    do: %{
      enabled: params["enabled"] == "true",
      pipeline_suggestions: params["pipeline_suggestions"] == "true",
      auto_approve: AutoApprove.clean(params["auto_approve"])
    }

  defp put_params(params, socket) do
    stored = socket.assigns.config.backends

    backends =
      stored
      |> put_backend(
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
      |> put_backend(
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

    base = %{
      enabled: params["enabled"] == "true",
      pipeline_suggestions: params["pipeline_suggestions"] == "true",
      auto_approve: AutoApprove.clean(params["auto_approve"]),
      backends: backends,
      default_backend: params["default_backend"] || "",
      anthropic_api_key: params["anthropic_api_key"] || "",
      clear_anthropic_api_key: params["clear_anthropic_api_key"] == "true",
      openai_api_key: params["openai_api_key"] || "",
      clear_openai_api_key: params["clear_openai_api_key"] == "true"
    }

    case Map.fetch(@users_values, params["users"] || "") do
      {:ok, users} when socket.assigns.multi_user? -> Map.put(base, :users, users)
      _ -> base
    end
  end

  defp put_backend(backends, id, fields) do
    Map.put(backends, id, Map.merge(Map.get(backends, id) || %{}, fields))
  end

  defp base_url_error(reason) when reason in [:loopback_address, :private_ip] do
    "is refused: a loopback or private address must first be allowed in the " <>
      "installation's allowed upstream addresses (#{SsrfAllowlist.where_to_allow()})"
  end

  defp base_url_error(reason) when reason in [:link_local, :metadata_service] do
    "is refused: a link-local or cloud metadata address is never allowed"
  end

  defp base_url_error(:reserved_upstream_name),
    do:
      "is refused: a plugin of this installation claims the name, and only its own calls reach it"

  defp base_url_error(:invalid), do: "must be an http:// or https:// address"

  defp base_url_error(:ipv6),
    do:
      "is refused: the proxy reaches a model server over IPv4 only; use a name or an IPv4 address"

  defp base_url_error(:no_address), do: "is refused: the name has no IPv4 address"

  defp base_url_error(reason) do
    "is refused (#{reason |> inspect() |> String.trim_leading(":") |> String.replace("_", " ")})"
  end

  defp fetch_error(:no_key), do: "no API key is saved"
  defp fetch_error({:http, status, _body}), do: "the provider answered HTTP #{status}"
  defp fetch_error({:unreachable, _error}), do: "the provider could not be reached"
  defp fetch_error({:too_large, _bytes}), do: "the provider's list is too long to read"
  defp fetch_error({:base_url, reason}), do: "the base URL " <> base_url_error(reason)

  defp fetch_error({:openai_api_key, :reenter}),
    do: "the base URL names another server, enter the API key again to fetch from it"

  defp fetch_error(other), do: inspect(other)

  # "a, b" -> ["a", "b"], duplicates and blanks dropped.
  defp model_list(value) do
    value
    |> trimmed()
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp model_values(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp model_values(_value), do: []

  defp trimmed(value) when is_binary(value), do: String.trim(value)
  defp trimmed(_value), do: ""

  defp string_value(value) when is_binary(value), do: value
  defp string_value(_value), do: ""

  defp notify_parent(msg), do: send(self(), {:settings_tab_notify, msg})

  ## Template helpers

  defp auto_approve_options,
    do: Enum.map(AutoApprove.labels(), fn {group, label} -> {Atom.to_string(group), label} end)

  defp auto_approve_label([]), do: "Nothing: every card asks"

  defp auto_approve_label(groups),
    do: Enum.map_join(groups, ", ", &AutoApprove.label/1)

  defp users_label(users) do
    value = to_string(users)
    Enum.find_value(@users_options, value, fn {label, v} -> v == value && label end)
  end

  defp default_label(nil), do: "Installation default"
  defp default_label(id), do: Backends.label(id)

  defp effort_label(id, value) do
    case List.keyfind(Backends.efforts(id), value, 0) do
      {_value, label} -> label
      nil -> "The model's default"
    end
  end

  defp tool_profile_label(id, value) do
    case List.keyfind(Backends.tool_profiles(id), value, 0) do
      {_value, label} -> label
      nil -> "All tools"
    end
  end

  defp status_text(:disabled), do: "Switched off"
  defp status_text(:no_key), do: "No API key"
  defp status_text(:no_model), do: "No model"
  defp status_text(nil), do: "Ready"

  # Sky and orange stay apart with red-green colour blindness; the words
  # carry the state either way.
  defp status_color(nil), do: "sky"
  defp status_color(:disabled), do: "gray"
  defp status_color(_problem), do: "orange"

  defp key_field(id), do: @key_fields |> Map.fetch!(id) |> elem(0)
  defp clear_field(id), do: @key_fields |> Map.fetch!(id) |> elem(1)

  defp key_set?(config, "anthropic_api"), do: config.anthropic_api_key_set?
  defp key_set?(config, "openai_api"), do: config.openai_api_key_set?

  defp backend_config(config, id), do: Map.get(config.backends, id) || %{}

  ## Template parts

  # The installation's backends a member who is not a super admin may run
  # on here: usable and shared (`Access.source/3`'s `:installation`).
  attr :shared_backends, :list, required: true
  attr :titled, :boolean, default: true

  defp installation_backends(assigns) do
    ~H"""
    <div id="tenant-assistant-installation-backends" class="space-y-2">
      <h3 :if={@titled} class="text-sm font-semibold text-gray-900 dark:text-white">
        Shared by the installation
      </h3>
      <%= if @shared_backends == [] do %>
        <p
          id="tenant-assistant-installation-none"
          class="text-sm text-gray-600 dark:text-gray-300"
        >
          The installation shares none of its backends with tenants. Super admins may still use
          them; every other member needs a backend of this tenant's own, below.
        </p>
      <% else %>
        <ul class="space-y-1 text-sm text-gray-700 dark:text-gray-300">
          <li
            :for={id <- @shared_backends}
            id={"tenant-assistant-installation-backend-#{id}"}
            class="flex items-center gap-2"
          >
            <.icon name="hero-check-circle" class="w-4 h-4 text-sky-600 dark:text-sky-400" />
            {Backends.label(id)}
          </li>
        </ul>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Set up by a super admin on Admin → Assistant; every member who may use the assistant
          here may run on these.
        </p>
      <% end %>
    </div>
    """
  end
end
