defmodule ReactiveProxyWeb.TenantShow.SettingsTab do
  @moduledoc """
  LiveComponent for managing tenant settings in the tenant page.
  Handles basic info, data masking, redaction, proxy settings, file storage, and rate limits.
  The assistant's card is `ReactiveProxyWeb.TenantShow.AssistantSection`,
  rendered here while the `:assistant` licensing gate is on.

  ## The assistant's fills (spec 058, R4)

  The tenant page passes `assistant_fill`, a proposal the user opened from
  the assistant's sidebar (`ReactiveProxy.Assistant.UiForms`), and
  `scroll_to`, a `?group=` card to bring into view. Each carries a `ref`
  and acts once. A fill opens the section's form as the Edit button would,
  builds the form's values with the section's own builder from the tenant
  with the proposal's values put in, marks the fields it set
  (`assistant:mark_filled`, answered in `app.js`), and shows a notice with
  each change and a **Discard** button that puts back what the form held
  before. The form's own Save is the confirmation; nothing is written by
  the fill. Save, Cancel or editing another section ends it.
  """

  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.ReactiveActionLink
  require Logger

  alias Ash.Resource.Info, as: ResourceInfo
  alias ReactiveProxy.Accounts.EffectiveRole
  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Assistant.Availability
  alias ReactiveProxy.Pipelines.BodySteps
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Proxy.PoolManager
  alias ReactiveProxy.Proxy.Streaming.{H1ConnectionPool, H2ConnectionHolder}
  alias ReactiveProxy.Search.MaskedSearch
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
  import ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers, only: [format_bytes: 1]

  # Valid section names for settings - prevents atom table exhaustion from user input
  @valid_sections ~w(basic masking redaction proxy file_storage rate_limits pool_tuning storage_tuning monitor store testing)a

  # Every card with an Edit button, by the section it opens.
  @sections ~w(basic masking redaction proxy file_storage rate_limits pool_tuning
               storage_tuning monitor store tree_views testing)

  @rate_limit_fields [
    :rate_limit_enabled,
    :rate_limit_http_per_second,
    :rate_limit_http_per_minute,
    :rate_limit_http_per_hour,
    :rate_limit_http_per_day,
    :rate_limit_http_per_week,
    :rate_limit_http_per_month,
    :rate_limit_websocket_per_second,
    :rate_limit_websocket_per_minute,
    :rate_limit_websocket_per_hour,
    :rate_limit_websocket_per_day,
    :rate_limit_websocket_per_week,
    :rate_limit_websocket_per_month
  ]

  @pool_tuning_fields [
    :streaming_h1_pool_size,
    :http1_pool_timeout_ms,
    :http1_idle_timeout_ms,
    :http2_max_connections_per_host,
    :http2_busy_threshold,
    :http2_fallback_to_http1,
    :http2_idle_timeout_ms,
    :read_timeout_ms,
    :inbound_body_min_rate_bytes_per_sec,
    :upstream_connect_timeout_ms,
    :inbound_http2_max_concurrent_streams
  ]

  @storage_tuning_fields [
    :body_max_size_bytes,
    :websocket_max_body_size_bytes
  ]

  @monitor_fields [
    :monitor_max_scan_rows,
    :search_sort_row_threshold
  ]

  # Pipeline store and cache limits (spec 062); nil = `Settings.Defaults`.
  @store_fields [
    :store_default_ttl_seconds,
    :store_max_entries,
    :store_max_value_bytes,
    :store_tenant_max_bytes,
    :store_tenant_max_entries,
    :cache_max_body_bytes,
    :cache_spill_threshold_bytes,
    :cache_wait_ms
  ]

  # Licensed settings this tab can move back to their free-tier defaults after
  # licensing stopped covering them: event param => {feature, settings section}.
  # The FIELDS come from `Tenant.licensed_settings_gates/0`, never from here.
  # The section only picks the post-save side effects (`"proxy"` clears the
  # tenant's connection pools when the bridging policy changes).
  @resettable_gates %{
    "rate_limiting" => {:rate_limiting, "rate_limits"},
    "protocol_bridging" => {:protocol_bridging, "proxy"}
  }

  @impl true
  def mount(socket) do
    # Merge general defaults with pool defaults and storage defaults
    storage_defaults = %{
      body_max_size_bytes: Defaults.body_max_size_bytes(),
      websocket_max_body_size_bytes: Defaults.websocket_max_body_size_bytes()
    }

    monitor_defaults = %{
      monitor_max_scan_rows: Defaults.monitor_max_scan_rows(),
      search_sort_row_threshold: Defaults.search_sort_row_threshold()
    }

    store_defaults = Map.new(@store_fields, &{&1, apply(Defaults, &1, [])})

    all_defaults =
      Defaults.all()
      |> Map.merge(Defaults.pool_defaults())
      |> Map.merge(storage_defaults)
      |> Map.merge(monitor_defaults)
      |> Map.merge(store_defaults)

    socket =
      socket
      |> assign(:editing_section, nil)
      |> assign(:form_data, %{})
      |> assign(:error, nil)
      |> assign(:defaults, all_defaults)
      |> assign(:assistant_filled, nil)
      |> assign(:assistant_refs, MapSet.new())
      |> assign(:body_off_confirm, nil)

    {:ok, socket}
  end

  @doc "The sections with an Edit button, as `?group=` names them."
  @spec sections() :: [String.t()]
  def sections, do: @sections

  @doc "The DOM id of a section's card."
  @spec card_id(String.t()) :: String.t()
  def card_id("rate_limits"), do: "rate-limits-card"
  def card_id(section), do: "settings-card-" <> String.replace(section, "_", "-")

  @doc "The DOM id of a section's edit form."
  @spec form_id(String.t()) :: String.t()
  def form_id(section), do: "edit-" <> String.replace(section, "_", "-") <> "-form"

  @impl true
  def update(%{id: id, tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:id, id)
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      # The page's mount answered it from its memberships; the Assistant
      # card reads no membership row of its own.
      |> assign(:is_tenant_admin, Map.get(assigns, :is_tenant_admin, false))
      |> assign(:lapsed_gates, lapsed_gates(tenant))
      |> assign(:masking_access, masking_access?())
      |> assign(:assistant_licensed?, Availability.licensed?())
      |> assign_mask_pattern_problems(tenant)
      |> once(assigns[:scroll_to], &scroll_to_card/2)
      |> once(assigns[:assistant_fill], &apply_assistant_fill/2)

    {:ok, socket}
  end

  # The tenant page re-renders this component for every tenant update with
  # the same assigns; each `ref` acts the first time only.
  defp once(socket, nil, _fun), do: socket

  defp once(socket, value, fun) do
    ref = ref_of(value)

    if MapSet.member?(socket.assigns.assistant_refs, ref) do
      socket
    else
      socket
      |> update(:assistant_refs, &MapSet.put(&1, ref))
      |> fun.(value)
    end
  end

  defp ref_of({_section, ref}), do: {:scroll, ref}
  defp ref_of(%{ref: ref}), do: {:fill, ref}

  defp scroll_to_card(socket, {section, _ref}),
    do: push_event(socket, "assistant:scroll_to", %{id: card_id(section)})

  defp apply_assistant_fill(socket, %{section: section} = fill) do
    tenant = socket.assigns.tenant
    defaults = socket.assigns.defaults

    if pro_only_section?(section) and not section_feature_enabled?(section) do
      Logger.warning(
        "[SettingsTab] assistant fill of #{section} refused for tenant #{tenant.id}: not licensed"
      )

      notify_parent({:error, "The assistant's change is to a section licensing does not cover"})
      socket
    else
      before = build_section_form_data(section, tenant, defaults)
      filled = build_section_form_data(section, struct(tenant, fill.values), defaults)
      fields = fill.values |> Map.keys() |> Enum.map(&Atom.to_string/1)

      socket
      |> assign(:editing_section, section)
      |> assign(:form_data, Map.merge(before, Map.take(filled, fields)))
      |> assign(:error, nil)
      |> assign(:assistant_filled, %{
        section: section,
        label: fill.label,
        fields: fields,
        before: Map.take(before, fields),
        changes: fill.changes
      })
      |> push_event("assistant:mark_filled", %{form: form_id(section), names: fields})
      |> push_event("assistant:scroll_to", %{id: form_id(section)})
    end
  end

  defp end_assistant_fill(%{assigns: %{assistant_filled: nil}} = socket), do: socket

  defp end_assistant_fill(socket) do
    form = form_id(socket.assigns.assistant_filled.section)

    socket
    |> assign(:assistant_filled, nil)
    |> push_event("assistant:clear_filled", %{form: form})
  end

  # Body patterns saved before the syntax check existed may not keep masked
  # values out of search; the card names them until the list is re-saved.
  # Each check probes Postgres, so it runs only when the list changes — the
  # parent re-renders this component for every tenant update.
  defp assign_mask_pattern_problems(socket, tenant) do
    patterns = tenant.mask_body_patterns || []

    if socket.assigns[:mask_pattern_problems_for] == patterns do
      socket
    else
      socket
      |> assign(:mask_pattern_problems_for, patterns)
      |> assign(:mask_pattern_problems, MaskedSearch.pattern_problems(patterns))
    end
  end

  @impl true
  def handle_event("edit_section", %{"section" => section}, socket) do
    if pro_only_section?(section) and not section_feature_enabled?(section) do
      {:noreply, socket}
    else
      form_data = build_section_form_data(section, socket.assigns.tenant, socket.assigns.defaults)

      socket =
        socket
        |> end_assistant_fill()
        |> assign(:editing_section, section)
        |> assign(:form_data, form_data)
        |> assign(:error, nil)
        |> assign(:body_off_confirm, nil)
        |> assign(:masking_access, masking_access?())

      {:noreply, socket}
    end
  end

  def handle_event("cancel_edit", _params, socket) do
    socket =
      socket
      |> end_assistant_fill()
      |> assign(:editing_section, nil)
      |> assign(:form_data, %{})
      |> assign(:error, nil)
      |> assign(:body_off_confirm, nil)

    {:noreply, socket}
  end

  # Puts back what the form held before the assistant's fill, for the fields
  # it set; what the user typed elsewhere stays.
  def handle_event("discard_assistant_fill", _params, socket) do
    case socket.assigns.assistant_filled do
      nil ->
        {:noreply, socket}

      %{before: before} ->
        {:noreply,
         socket
         |> update(:form_data, &Map.merge(&1, before))
         |> end_assistant_fill()}
    end
  end

  def handle_event("update_form", %{"form" => form_params}, socket) do
    socket = assign(socket, :form_data, form_params)
    {:noreply, socket}
  end

  def handle_event("save_section", %{"form" => form_params}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    section = socket.assigns.editing_section

    cond do
      pro_only_section?(section) and not section_feature_enabled?(section) ->
        {:noreply, assign(socket, :error, "This feature requires a PRO license")}

      turns_body_transformations_off?(section, tenant, form_params) ->
        confirm_body_transformations_off(socket, tenant, current_user, section, form_params)

      true ->
        save_section(socket, tenant, current_user, section, form_params)
    end
  end

  # The confirmation's Turn off: the save the dialog held back, as submitted.
  def handle_event("confirm_body_transformations_off", _params, socket) do
    case socket.assigns.body_off_confirm do
      %{section: section, params: form_params} ->
        socket = assign(socket, :body_off_confirm, nil)

        save_section(
          socket,
          socket.assigns.tenant,
          socket.assigns.current_user,
          section,
          form_params
        )

      nil ->
        {:noreply, socket}
    end
  end

  # The confirmation's Cancel (or Escape, or the backdrop): nothing is saved
  # and the form keeps what was typed into it.
  def handle_event("cancel_body_transformations_off", _params, socket) do
    {:noreply, assign(socket, :body_off_confirm, nil)}
  end

  # A write that moves a gated field back to its free-tier default is never
  # gated, so this goes through the same action and actor as a section save and
  # the policy passes. It is only offered (and only honoured) while the feature
  # is unlicensed AND a stored value still differs from its default: those
  # values keep applying on the data plane, and the edit form that could change
  # them is refused. The feature name is looked up in an allowlist, never
  # turned into an atom.
  def handle_event("reset_gated_fields", %{"feature" => feature_param}, socket) do
    tenant = socket.assigns.tenant

    case Map.fetch(@resettable_gates, feature_param) do
      {:ok, {feature, section}} ->
        if lapsed_gate?(tenant, feature) do
          reset_gated_fields(socket, tenant, feature, section)
        else
          Logger.warning(
            "[SettingsTab] reset_gated_fields refused for tenant #{tenant.id}: " <>
              "#{feature} is licensed or already at its defaults"
          )

          notify_parent({:error, "Nothing to reset"})
          {:noreply, socket}
        end

      :error ->
        Logger.warning(
          "[SettingsTab] reset_gated_fields refused for tenant #{tenant.id}: " <>
            "unknown feature #{inspect(feature_param)}"
        )

        {:noreply, socket}
    end
  end

  def handle_event("load_defaults", %{"section" => "redaction"}, socket) do
    # Disabling the button only hides the affordance; the event can still be
    # pushed. Loading defaults writes the redact_* lists, so it is refused for
    # the same reason those fields are locked.
    if redaction_editable?(socket.assigns.form_data) do
      load_section_defaults("redaction", socket)
    else
      {:noreply, socket}
    end
  end

  def handle_event("load_defaults", %{"section" => section}, socket) do
    load_section_defaults(section, socket)
  end

  def handle_event("force_apply_pools", _params, socket) do
    %{tenant: tenant, current_user: user} = socket.assigns

    # Closes every upstream connection the tenant holds, so it needs the role
    # the settings writes need. Read here: the page may have been opened
    # before a demotion.
    if EffectiveRole.at_least?(user, tenant.id, :tenant_admin) do
      force_apply_pools(socket, tenant)
    else
      Logger.warning(
        "Refused force_apply_pools for user #{inspect(user && user.id)} in tenant #{tenant.id}: " <>
          "not a tenant admin"
      )

      notify_parent({:error, "You don't have permission to apply pool settings"})
      {:noreply, socket}
    end
  end

  defp force_apply_pools(socket, tenant) do
    # Force remove all pools for this tenant. New connections are
    # spawned lazily under the current settings.
    streaming_h1 = H1ConnectionPool.stop_tenant(tenant.id)
    streaming_h2 = H2ConnectionHolder.stop_tenant(tenant.id)
    total_removed = streaming_h1 + streaming_h2

    Logger.info(
      "Force applied pool settings for tenant #{tenant.id}: removed #{total_removed} " <>
        "(streaming_h1=#{streaming_h1} streaming_h2=#{streaming_h2})"
    )

    notify_parent({:success, "Pool settings applied. #{total_removed} pools cleared."})

    {:noreply, socket}
  end

  defp load_section_defaults(section, socket) do
    case validate_section(section) do
      {:ok, section_atom} ->
        defaults = Defaults.section(section_atom)
        form_data = build_default_form_data(section, defaults, socket.assigns.tenant)

        socket =
          socket
          |> assign(:form_data, form_data)
          |> assign(:error, nil)

        {:noreply, socket}

      :error ->
        Logger.warning("Invalid section requested for load_defaults: #{inspect(section)}")
        {:noreply, assign(socket, :error, "Invalid section")}
    end
  end

  # A Proxy Settings save that turns body transformations off while the
  # tenant has them on: no body step runs after it, so the save asks first.
  defp turns_body_transformations_off?("proxy", tenant, form_params) do
    tenant.body_transformations_enabled == true and
      form_params["body_transformations_enabled"] != "true"
  end

  defp turns_body_transformations_off?(_section, _tenant, _form_params), do: false

  # Holds the save and opens the confirmation when an enabled pipeline has a
  # body step that holds a body; saves at once when none has. A failed read
  # still asks, saying the pipelines could not be listed.
  defp confirm_body_transformations_off(socket, tenant, current_user, section, form_params) do
    case Pipeline.list_enabled_pipelines_by_tenant(tenant.id,
           actor: current_user,
           tenant: tenant.id
         ) do
      {:ok, pipelines} ->
        affected = BodySteps.would_affect(tenant.id, pipelines)

        if map_size(affected) == 0 do
          save_section(socket, tenant, current_user, section, form_params)
        else
          {:noreply,
           assign(socket, :body_off_confirm, %{
             section: section,
             params: form_params,
             refuse: affected_pipelines(pipelines, affected, :refuse),
             bypass: affected_pipelines(pipelines, affected, :bypass),
             list_failed?: false
           })}
        end

      {:error, error} ->
        Logger.error(
          "Failed to read the pipelines of tenant #{tenant.id} before turning body " <>
            "transformations off: #{inspect(error)}"
        )

        {:noreply,
         assign(socket, :body_off_confirm, %{
           section: section,
           params: form_params,
           refuse: [],
           bypass: [],
           list_failed?: true
         })}
    end
  end

  # `{id, name}` of each pipeline with `effect`, in the read's order.
  defp affected_pipelines(pipelines, affected, effect) do
    for pipeline <- pipelines,
        id = to_string(pipeline.id),
        Map.get(affected, id) == effect,
        do: {id, pipeline.name}
  end

  defp save_section(socket, tenant, current_user, section, form_params) do
    update_params = build_section_update_params(section, form_params)

    case Tenant.update(tenant, update_params, actor: current_user) do
      {:ok, updated_tenant} ->
        handle_successful_section_update(socket, updated_tenant, section, update_params, tenant)

      {:error, changeset} ->
        Logger.error(
          "Failed to update tenant #{tenant.id} section #{section}: #{inspect(changeset)}"
        )

        {:noreply, assign(socket, :error, format_changeset_errors(changeset))}
    end
  end

  defp reset_gated_fields(socket, tenant, feature, section) do
    update_params = Map.new(gated_fields(feature), &{&1, attribute_default(&1)})

    case Tenant.update(tenant, update_params, actor: socket.assigns.current_user) do
      {:ok, updated_tenant} ->
        # Same refreshes as a section save, minus closing whatever other
        # section the operator happens to be editing.
        Settings.update_tenant_settings(updated_tenant.id, updated_tenant)
        maybe_clear_connection_pools(section, update_params, tenant)

        Logger.info("Reset #{feature} settings of tenant #{tenant.id} to their defaults")

        notify_parent({:tenant_updated, updated_tenant})
        notify_parent({:success, reset_success_message(feature)})

        {:noreply,
         socket
         |> assign(:tenant, updated_tenant)
         |> assign(:lapsed_gates, lapsed_gates(updated_tenant))}

      {:error, error} ->
        Logger.error(
          "Failed to reset #{feature} settings of tenant #{tenant.id} to defaults: " <>
            inspect(error)
        )

        notify_parent({:error, "Failed to reset: #{format_changeset_errors(error)}"})
        {:noreply, socket}
    end
  end

  defp reset_success_message(:rate_limiting), do: "Rate limiting reset to defaults"
  defp reset_success_message(:protocol_bridging), do: "Bridging policy reset to defaults"

  # The features (of the ones this tab can reset) that licensing no longer
  # covers while the tenant still stores a non-default value for them.
  defp lapsed_gates(tenant) do
    for {_param, {feature, _section}} <- @resettable_gates,
        lapsed_gate?(tenant, feature),
        do: feature
  end

  defp lapsed_gate?(tenant, feature) do
    not ReactiveProxy.Licensing.feature_enabled?(feature) and
      Enum.any?(gated_fields(feature), fn field ->
        ReactiveProxy.Licensing.sets_non_default?(Tenant, field, Map.get(tenant, field))
      end)
  end

  defp gated_fields(feature) do
    {^feature, fields} = List.keyfind(Tenant.licensed_settings_gates(), feature, 0)
    fields
  end

  # Mirrors `Licensing.sets_non_default?/3`: a zero-arity default is evaluated.
  defp attribute_default(field) do
    case ResourceInfo.attribute(Tenant, field) do
      %{default: default} when is_function(default, 0) -> default.()
      %{default: default} -> default
    end
  end

  # The windows whose counters are persisted, for the read-only lapsed card
  # (the edit form has no control for them, but they are part of the gate).
  defp persisted_rate_limit_windows(tenant) do
    for window <- ~w(second minute hour day week month),
        Map.get(tenant, String.to_existing_atom("rate_limit_persist_#{window}")) == true,
        do: window
  end

  # Safely converts section string to atom, preventing atom table exhaustion
  defp validate_section(section) when is_binary(section) do
    section_atom = String.to_existing_atom(section)

    if section_atom in @valid_sections do
      {:ok, section_atom}
    else
      :error
    end
  rescue
    ArgumentError -> :error
  end

  defp validate_section(_), do: :error

  # Build form data from defaults (for "Load Defaults" button)
  defp build_default_form_data("masking", defaults, tenant) do
    %{
      "mask_headers" => Enum.join(defaults.mask_headers || [], "\n"),
      "mask_query_params" => Enum.join(defaults.mask_query_params || [], "\n"),
      "mask_body_patterns" => Enum.join(defaults.mask_body_patterns || [], "\n"),
      "allow_filter_on_masked_data" => to_string(tenant.allow_filter_on_masked_data),
      "assistant_data_access" =>
        to_string(Map.get(defaults, :assistant_data_access) || :config_only)
    }
  end

  defp build_default_form_data("redaction", defaults, tenant) do
    %{
      "redaction_enabled" => to_string(tenant.redaction_enabled),
      "redact_headers" => Enum.join(defaults.redact_headers || [], "\n"),
      "redact_query_params" => Enum.join(defaults.redact_query_params || [], "\n"),
      "redact_body_patterns" => Enum.join(defaults.redact_body_patterns || [], "\n")
    }
  end

  defp build_default_form_data(_section, _defaults, _tenant), do: %{}

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:settings_tab_notify, msg})
  end

  # One value per line, for a textarea-backed list field. A function rather than
  # an inline `Enum.join(… || [], "\n")` so the calling clause stays inside
  # credo's complexity limit.
  defp join_lines(values), do: Enum.join(values || [], "\n")

  defp build_section_form_data("basic", tenant, _defaults) do
    %{"name" => tenant.name}
  end

  defp build_section_form_data("masking", tenant, _defaults) do
    %{
      "mask_headers" => Enum.join(tenant.mask_headers || [], "\n"),
      "mask_query_params" => Enum.join(tenant.mask_query_params || [], "\n"),
      "mask_body_patterns" => Enum.join(tenant.mask_body_patterns || [], "\n"),
      "allow_filter_on_masked_data" => to_string(tenant.allow_filter_on_masked_data || false),
      "assistant_data_access" => to_string(tenant.assistant_data_access || :config_only)
    }
  end

  defp build_section_form_data("redaction", tenant, _defaults) do
    %{
      "redaction_enabled" => to_string(tenant.redaction_enabled || false),
      "redact_headers" => Enum.join(tenant.redact_headers || [], "\n"),
      "redact_query_params" => Enum.join(tenant.redact_query_params || [], "\n"),
      "redact_body_patterns" => Enum.join(tenant.redact_body_patterns || [], "\n")
    }
  end

  defp build_section_form_data("proxy", tenant, _defaults) do
    Map.merge(proxy_recording_form_data(tenant), proxy_protocol_form_data(tenant))
  end

  defp build_section_form_data("file_storage", tenant, _defaults) do
    %{
      "save_large_payload_to_file_domains" =>
        Enum.join(tenant.save_large_payload_to_file_domains || [], "\n")
    }
  end

  defp build_section_form_data("rate_limits", tenant, _defaults) do
    Map.new(@rate_limit_fields, fn field ->
      default = if field == :rate_limit_enabled, do: false, else: ""
      {to_string(field), to_string(Map.get(tenant, field) || default)}
    end)
  end

  defp build_section_form_data("pool_tuning", tenant, _defaults) do
    Map.new(@pool_tuning_fields, fn field ->
      tenant_value = Map.get(tenant, field)
      {to_string(field), format_pool_setting(tenant_value)}
    end)
  end

  defp build_section_form_data("storage_tuning", tenant, _defaults) do
    Map.new(@storage_tuning_fields, fn field ->
      tenant_value = Map.get(tenant, field)
      {to_string(field), format_pool_setting(tenant_value)}
    end)
  end

  defp build_section_form_data("monitor", tenant, _defaults) do
    Map.new(@monitor_fields, fn field ->
      tenant_value = Map.get(tenant, field)
      {to_string(field), format_pool_setting(tenant_value)}
    end)
  end

  defp build_section_form_data("store", tenant, _defaults) do
    Map.new(@store_fields, fn field ->
      {to_string(field), format_pool_setting(Map.get(tenant, field))}
    end)
  end

  defp build_section_form_data("tree_views", tenant, _defaults) do
    Map.new(
      [:default_test_organize_by, :default_pipeline_organize_by, :default_search_organize_by],
      fn field -> {to_string(field), Enum.join(Map.get(tenant, field) || [], ", ")} end
    )
  end

  defp build_section_form_data("testing", tenant, _defaults) do
    patterns = tenant.ignored_diff_patterns || %{}

    %{
      "strip_mock_response_headers" => join_lines(tenant.strip_mock_response_headers),
      "auto_mock_create_enabled" => to_string(tenant.auto_mock_create_enabled != false),
      "auto_mock_update_enabled" => to_string(tenant.auto_mock_update_enabled != false),
      "auto_mock_delete_enabled" => to_string(tenant.auto_mock_delete_enabled != false),
      "ignored_diff_headers" => extract_pattern_list(patterns, ["headers", "ignored"], "name"),
      "ignored_diff_header_patterns" =>
        extract_pattern_list(patterns, ["headers", "ignored_patterns"], "pattern"),
      "ignored_diff_body_fields" =>
        extract_pattern_list(patterns, ["body", "ignored_field_patterns"], "path"),
      "ignored_diff_xml_elements" =>
        extract_pattern_list(patterns, ["body", "ignored_xml_element_patterns"], "path"),
      "ignored_diff_text_lines" =>
        extract_text_line_pattern_list(patterns, ["body", "ignored_text_line_patterns"]),
      "assertion_ignored_fields" =>
        (tenant.assertion_ignored_field_patterns || [])
        |> Enum.map(&(&1["path"] || ""))
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n"),
      "staleness_sample_size" => to_string(tenant.staleness_sample_size || 10),
      "staleness_similarity_threshold" => to_string(tenant.staleness_similarity_threshold || 0.7),
      "staleness_window_hours" => to_string(tenant.staleness_window_hours || 24),
      "staleness_check_interval_hours" => to_string(tenant.staleness_check_interval_hours || 4),
      "staleness_max_pending_candidates" =>
        to_string(tenant.staleness_max_pending_candidates || 10)
    }
  end

  defp build_section_form_data(_section, _tenant, _defaults), do: %{}

  defp proxy_recording_form_data(tenant) do
    %{
      "recording_mode" => to_string(tenant.recording_mode || :record_all),
      "ignored_hosts" => Enum.join(tenant.ignored_hosts || [], "\n"),
      "recorded_hosts" => Enum.join(tenant.recorded_hosts || [], "\n"),
      "websocket_close_on_recording_stop" =>
        to_string(tenant.websocket_close_on_recording_stop == true),
      "pipeline_calls_send_traceparent" =>
        to_string(tenant.pipeline_calls_send_traceparent == true),
      "retry_policy" => to_string(tenant.retry_policy || :safe),
      "enable_response_decompression" => to_string(tenant.enable_response_decompression != false),
      # Body inspection and body matching: two independent caps and the
      # switch that allows body conditions to be evaluated at all. The caps
      # are the values in force, so a save writes a clamped value back.
      "body_inspect_max_bytes" => to_string(body_inspect_cap_in_force(tenant)),
      "body_matching_enabled" => to_string(tenant.body_matching_enabled || false),
      "body_transformations_enabled" => to_string(tenant.body_transformations_enabled || false),
      "body_match_max_bytes" => to_string(body_match_cap_in_force(tenant)),
      "spool_threshold_bytes" =>
        to_string(tenant.spool_threshold_bytes || Defaults.spool_threshold_bytes()),
      "script_cache_max_entries" =>
        to_string(tenant.script_cache_max_entries || Defaults.script_cache_max_entries()),
      "pipeline_error_detail" => to_string(tenant.pipeline_error_detail || :none)
    }
  end

  # The body caps the card shows, in the read-only view and in the edit form:
  # the stored value clamped to its ceiling, the default when nothing is
  # stored. A row saved before the maxima existed can hold a larger value;
  # traffic already uses the clamped one (`Settings.get_body_match_max_bytes/1`,
  # `Settings.get_body_inspect_max_bytes/1`), and showing the stored number
  # would put a value in the box that the input's `max` and the resource both
  # refuse, so the card could not be saved until it was lowered by hand.
  defp body_match_cap_in_force(tenant) do
    min(tenant.body_match_max_bytes || 65_536, Defaults.body_match_max_bytes_ceiling())
  end

  defp body_inspect_cap_in_force(tenant) do
    min(tenant.body_inspect_max_bytes || 1_048_576, Defaults.body_inspect_max_bytes_ceiling())
  end

  defp proxy_protocol_form_data(tenant) do
    %{
      "allowed_inbound_protocols" =>
        Enum.map(
          tenant.allowed_inbound_protocols || [:http1, :https1, :h2c, :h2, :ws, :wss],
          &to_string/1
        ),
      "allowed_outbound_protocols" =>
        Enum.map(
          tenant.allowed_outbound_protocols || [:http1, :https1, :h2c, :h2],
          &to_string/1
        ),
      "protocol_bridging" => to_string(tenant.protocol_bridging || :any),
      "allowed_protocol_bridges" => Enum.map(tenant.allowed_protocol_bridges || [], &to_string/1),
      # T112: Bridge operator controls (FR-013).
      "streaming_bridge_h2_to_h1" => to_string(tenant.streaming_bridge_h2_to_h1 || :auto),
      "streaming_bridge_h1_to_h2" => to_string(tenant.streaming_bridge_h1_to_h2 || :auto),
      "bridge_refusal_action" => to_string(tenant.bridge_refusal_action || :error)
    }
  end

  defp extract_pattern_list(patterns, [section, key], field) do
    case get_in(patterns, [section, key]) do
      list when is_list(list) -> Enum.map_join(list, "\n", fn r -> r[field] || "" end)
      _ -> ""
    end
  end

  # Inverse of extract_text_line_pattern_list: "line:N" → %{"line" => N},
  # anything else is treated as a regex pattern. Invalid regexes are dropped
  # with a warning so they never silently "match nothing" at diff-check time.
  defp parse_text_line_pattern("line:" <> rest) do
    case Integer.parse(String.trim(rest)) do
      {n, ""} ->
        %{"line" => n, "reason" => "Tenant-level ignore"}

      _ ->
        Logger.warning(
          "[SettingsTab] Dropping invalid line-number pattern: line:#{inspect(rest)}"
        )

        nil
    end
  end

  defp parse_text_line_pattern(regex) when is_binary(regex) and regex != "" do
    case Regex.compile(regex) do
      {:ok, _} ->
        %{"regex" => regex, "reason" => "Tenant-level ignore"}

      {:error, reason} ->
        Logger.warning(
          "[SettingsTab] Dropping invalid text regex pattern #{inspect(regex)}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp parse_text_line_pattern(_), do: nil

  # Text line patterns are either %{"line" => N} (rendered as "line:N")
  # or %{"regex" => "..."} (rendered verbatim).
  defp extract_text_line_pattern_list(patterns, [section, key]) do
    case get_in(patterns, [section, key]) do
      list when is_list(list) ->
        Enum.map_join(list, "\n", fn
          %{"line" => line} when not is_nil(line) -> "line:#{line}"
          %{"regex" => regex} when is_binary(regex) -> regex
          _ -> ""
        end)

      _ ->
        ""
    end
  end

  defp build_section_update_params("basic", params), do: %{name: params["name"]}

  # Whether search may match masked values belongs to the masking_access
  # gate. Without it the switch is disabled, and a disabled input submits
  # nothing: reading that as `false` would rewrite a value stored while the
  # gate was on, so the field is left out and the stored value stays. The
  # mask lists themselves are not gated.
  defp build_section_update_params("masking", params) do
    base = %{
      mask_headers: parse_list_field(params["mask_headers"]),
      mask_query_params: parse_list_field(params["mask_query_params"]),
      mask_body_patterns: parse_list_field(params["mask_body_patterns"])
    }

    # A value outside the three levels is left out, so the stored one stays.
    base =
      case assistant_data_access(params["assistant_data_access"]) do
        nil -> base
        level -> Map.put(base, :assistant_data_access, level)
      end

    if masking_access?() do
      Map.put(
        base,
        :allow_filter_on_masked_data,
        params["allow_filter_on_masked_data"] == "true"
      )
    else
      base
    end
  end

  defp build_section_update_params("redaction", params) do
    %{
      redaction_enabled: params["redaction_enabled"] == "true",
      redact_headers: parse_list_field(params["redact_headers"]),
      redact_query_params: parse_list_field(params["redact_query_params"]),
      redact_body_patterns: parse_list_field(params["redact_body_patterns"])
    }
  end

  defp build_section_update_params("proxy", params) do
    base = %{
      recording_mode: safe_to_existing_atom(params["recording_mode"]),
      ignored_hosts: parse_list_field(params["ignored_hosts"]),
      recorded_hosts: parse_list_field(params["recorded_hosts"]),
      # An unticked box submits nothing, which reads as off.
      websocket_close_on_recording_stop: params["websocket_close_on_recording_stop"] == "true",
      pipeline_calls_send_traceparent: params["pipeline_calls_send_traceparent"] == "true",
      allowed_inbound_protocols: parse_atom_list_field(params["allowed_inbound_protocols"]),
      allowed_outbound_protocols: parse_atom_list_field(params["allowed_outbound_protocols"]),
      retry_policy: safe_to_existing_atom(params["retry_policy"]),
      enable_response_decompression: params["enable_response_decompression"] == "true",
      body_inspect_max_bytes: parse_integer_field(params["body_inspect_max_bytes"]) || 1_048_576,
      # An unticked box submits nothing, which reads as off.
      body_matching_enabled: params["body_matching_enabled"] == "true",
      body_transformations_enabled: params["body_transformations_enabled"] == "true",
      body_match_max_bytes: parse_integer_field(params["body_match_max_bytes"]) || 65_536,
      spool_threshold_bytes:
        parse_integer_field(params["spool_threshold_bytes"]) || Defaults.spool_threshold_bytes(),
      script_cache_max_entries:
        parse_integer_field(params["script_cache_max_entries"]) ||
          Defaults.script_cache_max_entries(),
      pipeline_error_detail: safe_to_existing_atom(params["pipeline_error_detail"]) || :none,
      # T112: Bridge operator controls (FR-013).
      streaming_bridge_h2_to_h1: safe_to_existing_atom(params["streaming_bridge_h2_to_h1"]),
      streaming_bridge_h1_to_h2: safe_to_existing_atom(params["streaming_bridge_h1_to_h2"]),
      bridge_refusal_action: safe_to_existing_atom(params["bridge_refusal_action"])
    }

    # Protocol bridging is a PRO feature — strip from params on Free tier
    if ReactiveProxy.Licensing.feature_enabled?(:protocol_bridging) do
      Map.merge(base, %{
        protocol_bridging: safe_to_existing_atom(params["protocol_bridging"]),
        allowed_protocol_bridges: parse_atom_list_field(params["allowed_protocol_bridges"])
      })
    else
      base
    end
  end

  defp build_section_update_params("file_storage", params) do
    %{
      save_large_payload_to_file_domains:
        parse_list_field(params["save_large_payload_to_file_domains"])
    }
  end

  defp build_section_update_params("rate_limits", params) do
    %{
      rate_limit_enabled: params["rate_limit_enabled"] == "true",
      rate_limit_http_per_second: parse_integer_field(params["rate_limit_http_per_second"]),
      rate_limit_http_per_minute: parse_integer_field(params["rate_limit_http_per_minute"]),
      rate_limit_http_per_hour: parse_integer_field(params["rate_limit_http_per_hour"]),
      rate_limit_http_per_day: parse_integer_field(params["rate_limit_http_per_day"]),
      rate_limit_http_per_week: parse_integer_field(params["rate_limit_http_per_week"]),
      rate_limit_http_per_month: parse_integer_field(params["rate_limit_http_per_month"]),
      rate_limit_websocket_per_second:
        parse_integer_field(params["rate_limit_websocket_per_second"]),
      rate_limit_websocket_per_minute:
        parse_integer_field(params["rate_limit_websocket_per_minute"]),
      rate_limit_websocket_per_hour: parse_integer_field(params["rate_limit_websocket_per_hour"]),
      rate_limit_websocket_per_day: parse_integer_field(params["rate_limit_websocket_per_day"]),
      rate_limit_websocket_per_week: parse_integer_field(params["rate_limit_websocket_per_week"]),
      rate_limit_websocket_per_month:
        parse_integer_field(params["rate_limit_websocket_per_month"])
    }
  end

  defp build_section_update_params("pool_tuning", params) do
    %{
      streaming_h1_pool_size: parse_integer_field(params["streaming_h1_pool_size"]),
      http1_pool_timeout_ms: parse_integer_field(params["http1_pool_timeout_ms"]),
      http1_idle_timeout_ms: parse_integer_field(params["http1_idle_timeout_ms"]),
      http2_max_connections_per_host:
        parse_integer_field(params["http2_max_connections_per_host"]),
      http2_busy_threshold: parse_float_field(params["http2_busy_threshold"]),
      http2_fallback_to_http1: parse_boolean_field(params["http2_fallback_to_http1"]),
      http2_idle_timeout_ms: parse_integer_field(params["http2_idle_timeout_ms"]),
      read_timeout_ms: parse_integer_field(params["read_timeout_ms"]),
      inbound_body_min_rate_bytes_per_sec:
        parse_integer_field(params["inbound_body_min_rate_bytes_per_sec"]),
      upstream_connect_timeout_ms: parse_integer_field(params["upstream_connect_timeout_ms"])
      # inbound_http2_max_concurrent_streams is rendered disabled (per-tenant
      # enforcement is not implemented), so the browser never submits it;
      # casting the absent param would reset the stored value on every save.
    }
  end

  defp build_section_update_params("storage_tuning", params) do
    %{
      body_max_size_bytes: parse_integer_field(params["body_max_size_bytes"]),
      websocket_max_body_size_bytes: parse_integer_field(params["websocket_max_body_size_bytes"])
    }
  end

  defp build_section_update_params("monitor", params) do
    %{
      monitor_max_scan_rows: parse_integer_field(params["monitor_max_scan_rows"]),
      search_sort_row_threshold: parse_integer_field(params["search_sort_row_threshold"])
    }
  end

  defp build_section_update_params("store", params) do
    Map.new(@store_fields, fn field ->
      {field, parse_integer_field(params[to_string(field)])}
    end)
  end

  # The Tests default belongs to the testing field group but is edited here,
  # beside the other lists' defaults; the testing card no longer submits it.
  defp build_section_update_params("tree_views", params) do
    %{
      default_test_organize_by: parse_csv_list(params["default_test_organize_by"]),
      default_pipeline_organize_by: parse_csv_list(params["default_pipeline_organize_by"]),
      default_search_organize_by: parse_csv_list(params["default_search_organize_by"])
    }
  end

  defp build_section_update_params("testing", params) do
    headers_map = build_testing_headers_map(params)
    body_map = build_testing_body_map(params)

    ignored_diff_patterns =
      %{}
      |> put_if_not_empty("headers", headers_map)
      |> put_if_not_empty("body", body_map)

    %{
      strip_mock_response_headers: parse_list_field(params["strip_mock_response_headers"]),
      auto_mock_create_enabled: params["auto_mock_create_enabled"] == "true",
      auto_mock_update_enabled: params["auto_mock_update_enabled"] == "true",
      auto_mock_delete_enabled: params["auto_mock_delete_enabled"] == "true",
      ignored_diff_patterns: ignored_diff_patterns,
      assertion_ignored_field_patterns: build_assertion_ignore_patterns(params)
    }
    |> Map.merge(staleness_update_params(params))
  end

  defp build_section_update_params(_section, _params), do: %{}

  @staleness_tuning_fields [
    staleness_sample_size: :integer,
    staleness_similarity_threshold: :float,
    staleness_window_hours: :integer,
    staleness_check_interval_hours: :integer,
    staleness_max_pending_candidates: :integer
  ]

  # All staleness tuning is gated behind the :advanced_staleness licensed
  # feature, so the fields are not rendered (and the params absent) on
  # unlicensed installs. Only fields the form actually submitted go into the
  # update — casting an absent field (even as its current value) would trip
  # the ChangingAnyAttribute license gate for a downgraded tenant and block
  # the unrelated testing settings in the same save. Absent or blank fields
  # simply keep their stored value (the attributes are NOT NULL).
  defp staleness_update_params(params) do
    Enum.reduce(@staleness_tuning_fields, %{}, fn {field, type}, acc ->
      case parse_staleness_field(type, params[Atom.to_string(field)]) do
        nil -> acc
        value -> Map.put(acc, field, value)
      end
    end)
  end

  defp parse_staleness_field(:integer, value), do: parse_integer_field(value)
  defp parse_staleness_field(:float, value), do: parse_float_field(value)

  defp build_testing_headers_map(params) do
    ignored_headers =
      params["ignored_diff_headers"]
      |> parse_lines()
      |> Enum.map(fn name ->
        %{
          "name" => name,
          "change_types" => ["added", "removed", "changed"],
          "reason" => "Tenant-level ignore"
        }
      end)

    ignored_header_patterns =
      params["ignored_diff_header_patterns"]
      |> parse_lines()
      |> Enum.map(fn pattern ->
        %{"pattern" => pattern, "reason" => "Tenant-level ignore"}
      end)

    %{}
    |> put_if_not_empty("ignored", ignored_headers)
    |> put_if_not_empty("ignored_patterns", ignored_header_patterns)
  end

  # Assertion ignore paths are stored on their own attribute, NOT folded into
  # ignored_diff_patterns: staleness ignoring and assertion ignoring are
  # separate decisions, and merging them would change test outcomes for every
  # tenant that had only configured staleness rules.
  defp build_assertion_ignore_patterns(params) do
    params["assertion_ignored_fields"]
    |> parse_lines()
    |> Enum.map(fn path -> %{"path" => path, "reason" => "Tenant-level ignore"} end)
  end

  defp build_testing_body_map(params) do
    ignored_body_fields =
      params["ignored_diff_body_fields"]
      |> parse_lines()
      |> Enum.map(fn path -> %{"path" => path, "reason" => "Tenant-level ignore"} end)

    ignored_xml_elements =
      params["ignored_diff_xml_elements"]
      |> parse_lines()
      |> Enum.map(fn path -> %{"path" => path, "reason" => "Tenant-level ignore"} end)

    ignored_text_lines =
      params["ignored_diff_text_lines"]
      |> parse_lines()
      |> Enum.map(&parse_text_line_pattern/1)
      |> Enum.reject(&is_nil/1)

    %{}
    |> put_if_not_empty("ignored_field_patterns", ignored_body_fields)
    |> put_if_not_empty("ignored_xml_element_patterns", ignored_xml_elements)
    |> put_if_not_empty("ignored_text_line_patterns", ignored_text_lines)
  end

  defp parse_csv_list(nil), do: []

  defp parse_csv_list(str) do
    str
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_lines(nil), do: []

  defp parse_lines(str) do
    str
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp put_if_not_empty(map, _key, value) when value in [[], %{}], do: map
  defp put_if_not_empty(map, key, value), do: Map.put(map, key, value)

  defp handle_successful_section_update(
         socket,
         updated_tenant,
         section,
         update_params,
         original_tenant
       ) do
    Settings.update_tenant_settings(updated_tenant.id, updated_tenant)
    maybe_clear_connection_pools(section, update_params, original_tenant)

    socket =
      socket
      |> end_assistant_fill()
      |> assign(:editing_section, nil)
      |> assign(:form_data, %{})
      |> assign(:error, nil)

    notify_parent({:tenant_updated, updated_tenant})
    notify_parent({:success, "Settings updated successfully"})

    {:noreply, socket}
  end

  defp maybe_clear_connection_pools("proxy", update_params, tenant) do
    outbound_changed = protocol_field_changed?(update_params, :allowed_outbound_protocols, tenant)
    inbound_changed = protocol_field_changed?(update_params, :allowed_inbound_protocols, tenant)
    bridging_changed = protocol_field_changed?(update_params, :protocol_bridging, tenant)

    if outbound_changed || inbound_changed || bridging_changed do
      H1ConnectionPool.stop_tenant(tenant.id)
      H2ConnectionHolder.stop_tenant(tenant.id)

      Logger.info(
        "Cleared connection pools for tenant #{tenant.id} due to protocol settings change"
      )
    end
  end

  defp maybe_clear_connection_pools("pool_tuning", update_params, tenant) do
    # Check if any pool settings actually changed
    pool_settings_changed = pool_tuning_settings_changed?(update_params, tenant)

    if pool_settings_changed do
      # Graceful recreation: requests from now on get pools built under the
      # new values; the existing pools are closed once idle (PoolManager).
      case PoolManager.recreate_pools(tenant.id, update_params) do
        {:ok, status} ->
          Logger.info("Pool recreation for tenant #{tenant.id}: #{status}")

        {:error, :already_recreating} ->
          Logger.warning("Pool recreation already in progress for tenant #{tenant.id}")

        {:error, reason} ->
          Logger.error(
            "Failed to initiate pool recreation for tenant #{tenant.id}: #{inspect(reason)}"
          )
      end
    end
  end

  defp maybe_clear_connection_pools(_section, _update_params, _tenant), do: :ok

  defp protocol_field_changed?(params, field, tenant) do
    Map.has_key?(params, field) &&
      Map.get(params, field) != Map.get(tenant, field)
  end

  defp pool_tuning_settings_changed?(params, tenant) do
    Enum.any?(params, fn {field, new_value} -> new_value != Map.get(tenant, field) end)
  end

  defp parse_list_field(string) when is_binary(string) do
    string
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_list_field(_), do: []

  # Parse checkbox group values to atom list. Unchecked checkboxes send no value,
  # so missing key = empty list.
  defp parse_atom_list_field(nil), do: []

  defp parse_atom_list_field(values) when is_list(values) do
    Enum.map(values, &safe_to_existing_atom/1)
    |> Enum.reject(&is_nil/1)
  end

  defp parse_atom_list_field(value) when is_binary(value) do
    [safe_to_existing_atom(value)] |> Enum.reject(&is_nil/1)
  end

  defp parse_atom_list_field(_), do: []

  defp parse_integer_field(nil), do: nil
  defp parse_integer_field(""), do: nil

  defp parse_integer_field(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_integer_field(value) when is_integer(value), do: value

  defp parse_float_field(nil), do: nil
  defp parse_float_field(""), do: nil

  defp parse_float_field(value) when is_binary(value) do
    case Float.parse(value) do
      {float, ""} -> float
      _ -> nil
    end
  end

  defp parse_float_field(value) when is_float(value), do: value
  defp parse_float_field(value) when is_integer(value), do: value / 1

  # Parse boolean field - "true"/"false" strings, nil for empty/unset
  defp parse_boolean_field(nil), do: nil
  defp parse_boolean_field(""), do: nil
  defp parse_boolean_field("true"), do: true
  defp parse_boolean_field("false"), do: false
  defp parse_boolean_field(value) when is_boolean(value), do: value

  # Safely convert string to existing atom, returning nil for unknown values.
  # Unknown values are logged and passed as nil — Ash changeset validation
  # will reject nil on non-nullable enum fields.
  defp safe_to_existing_atom(nil), do: nil

  defp safe_to_existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError ->
      Logger.warning("[SettingsTab] Unknown atom value in form submission: #{inspect(value)}")
      nil
  end

  # Format pool setting for display in form
  defp format_pool_setting(nil), do: ""
  defp format_pool_setting(value), do: to_string(value)

  # `Tenant.update/3` returns an `Ash.Error.Invalid`, never a changeset;
  # ErrorMessage renders its inner errors with their field names.
  defp format_changeset_errors(error), do: ReactiveProxy.ErrorMessage.human(error)

  # The Store and cache card's fields, in the order it shows them: label,
  # unit, the attribute's range and one sentence on what the limit bounds.
  @store_field_specs [
    %{
      field: :store_default_ttl_seconds,
      label: "Default time to live",
      unit: :seconds,
      min: 0,
      max: 31_536_000,
      help:
        "How long an entry lives when the write names no TTL; 0 keeps it until it is evicted, deleted or the instance restarts."
    },
    %{
      field: :store_max_entries,
      label: "Entries per store",
      unit: :entries,
      min: 1,
      max: 1_000_000,
      help:
        "Most entries one named store holds on each proxy instance; past it the entries read least recently are evicted."
    },
    %{
      field: :store_max_value_bytes,
      label: "Largest value",
      unit: :bytes,
      min: 1024,
      max: 16_777_216,
      help:
        "Largest single value a write may store; a larger one fails with store_value_too_large."
    },
    %{
      field: :store_tenant_max_bytes,
      label: "Tenant memory",
      unit: :bytes,
      min: 1_048_576,
      max: 4_294_967_296,
      help:
        "Most memory all of the tenant's stores hold together on one proxy instance; a store's own limit cannot go past it."
    },
    %{
      field: :store_tenant_max_entries,
      label: "Tenant entries",
      unit: :entries,
      min: 1,
      max: 10_000_000,
      help: "Most entries all of the tenant's stores hold together on one proxy instance."
    },
    %{
      field: :cache_max_body_bytes,
      label: "Largest cached body",
      unit: :bytes,
      min: 0,
      max: 2_147_483_648,
      help: "Largest response body a cache keeps; 0 turns response caching off."
    },
    %{
      field: :cache_spill_threshold_bytes,
      label: "Spill to file above",
      unit: :bytes,
      min: 0,
      max: 16_777_216,
      help: "A cached response body larger than this is kept in a file instead of memory."
    },
    %{
      field: :cache_wait_ms,
      label: "Fill wait",
      unit: :ms,
      min: 0,
      max: 60_000,
      help:
        "How long a request waits for another request already filling the same cache entry; 0 does not wait."
    }
  ]

  defp store_field_specs, do: @store_field_specs

  defp store_unit_label(:seconds), do: "seconds"
  defp store_unit_label(:entries), do: "entries"
  defp store_unit_label(:bytes), do: "bytes"
  defp store_unit_label(:ms), do: "milliseconds"

  # A Store and cache value as the card shows it: the number with its unit,
  # bytes also in a human size.
  defp format_store_value(value, :bytes) when is_integer(value) and value >= 1024,
    do: "#{format_integer(value)} bytes (#{format_bytes(value)})"

  defp format_store_value(value, unit), do: "#{format_integer(value)} #{store_unit_label(unit)}"

  defp store_input_id(field), do: "tenant-settings-" <> String.replace(to_string(field), "_", "-")

  # A one-value-per-line textarea's example lines. Kept out of the template
  # because the HEEx formatter rewrites a `{"a\nb"}` attribute into a plain
  # `"a\nb"` attribute, where the `\n` is two literal characters.
  defp lines_placeholder(lines), do: Enum.join(lines, "\n")

  @doc false
  # Redaction patterns only take effect when the enable flag is ticked, and a
  # form full of patterns otherwise reads as "sensitive data is being removed"
  # when nothing is. The inputs are readonly rather than disabled on purpose:
  # a disabled input submits no value, so saving with the flag off would run
  # parse_list_field/1 over a missing param and silently wipe patterns the
  # tenant had already configured.
  def redaction_editable?(form_data), do: form_data["redaction_enabled"] == "true"

  @assistant_data_access_levels [
    {"config_only", :config_only, "Configuration only"},
    {"masked", :masked, "Traffic, masked"},
    {"unmasked", :unmasked, "Traffic, unmasked"}
  ]

  # {label, value} pairs for the masking card's "Assistant data access" select.
  defp assistant_data_access_options,
    do: Enum.map(@assistant_data_access_levels, fn {value, _atom, label} -> {label, value} end)

  # The label the masking card shows for a stored level.
  defp assistant_data_access_label(level) do
    Enum.find_value(@assistant_data_access_levels, "Configuration only", fn
      {_value, ^level, label} -> label
      _ -> nil
    end)
  end

  defp assistant_data_access(value) do
    Enum.find_value(@assistant_data_access_levels, fn
      {^value, atom, _label} -> atom
      _ -> nil
    end)
  end

  defp masking_access?, do: ReactiveProxy.Licensing.feature_enabled?(:masking_access)

  defp pro_only_section?(section) when section in ~w(rate_limits), do: true
  defp pro_only_section?(_), do: false

  defp section_feature_enabled?("rate_limits"),
    do: ReactiveProxy.Licensing.feature_enabled?(:rate_limiting)

  defp section_feature_enabled?(_), do: true
end
