defmodule AlterneraWeb.TenantShow.SettingsTab do
  @moduledoc """
  The tenant page's edit-in-place settings pages: Overview (basic
  information), Settings, Privacy, Rate limits, Auto-mock and staleness,
  Performance, Storage and Display. The settings pages of one group of the
  tenant page (`TenantShow.Groups`) are one form: the tenant page passes the
  group as `page`, and the form shows the sections `sections_of/1` lists,
  always editable.

  ## One form per group

  The form holds every field of the page's sections (`form_data`), next to
  the same fields built from the stored tenant (`saved_form`). A field whose
  value differs from the stored one is in `changed`, drawn with a blue left
  edge (`Components.SettingRow`), and the bar at the foot of the page counts them
  with Discard and Save. Every change event merges the posted fields over
  the form, so a field the page does not draw (the bridge list while the
  policy is not Explicit, a disabled box) keeps its stored value. Values
  are compared as they would be saved: line endings and trailing blanks of
  a text box do not count, nor the order of a chip group.

  Save writes each changed section through its own update, in the page's
  order (`Tenant.update/3` with the section's params, its cache refresh and
  its pool side effects, exactly as each card's own Save did). A section
  that fails keeps its edits and shows its error; the others are saved and
  stop counting as changed. The tenant page is told which fields are
  unsaved (`{:edited, fields}`), so leaving the page asks first; while any
  are, `UnsavedGuard` asks before a reload or a navigation away.

  The assistant's own card is not here: it is the Settings page of the
  tenant page's Assistant group (`AlterneraWeb.TenantShow.AssistantSection`).

  ## The assistant's fills (spec 058, R4)

  The tenant page passes `assistant_fill`, a proposal the user opened from
  the assistant's sidebar (`Alternera.Assistant.UiForms`), and
  `scroll_to`, a `?group=` card to bring into view; it opens the page that
  holds the section first. Each carries a `ref` and acts once. A fill puts
  the proposal's values into the page's form, marks the fields it set
  (`assistant:mark_filled`, answered in `app.js`), and shows a notice with
  each change and a **Discard** button that puts back what the form held
  before. The page's own Save is the confirmation; nothing is written by
  the fill. Save or Discard ends it.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.SettingRow
  import AlterneraWeb.Components.SaveBar, only: [save_bar: 1]
  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.Tenant
  alias Alternera.DatabaseOfflineMode
  alias Alternera.MaskedSearch
  alias Alternera.Pipelines.BodySteps
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.PoolManager
  alias Alternera.Proxy.Streaming.{H1ConnectionPool, H2ConnectionHolder}
  alias Alternera.Settings
  alias Alternera.Settings.Defaults
  alias AlterneraWeb.AdminLive
  alias AlterneraWeb.TenantShow.Groups
  alias AlterneraWeb.TenantShow.SettingsIndex
  alias Ash.Resource.Info, as: ResourceInfo
  import AlterneraWeb.ProxyMonitor.Shared.FormatHelpers, only: [format_bytes: 1]

  # Valid section names for settings - prevents atom table exhaustion from user input
  @valid_sections ~w(basic masking redaction proxy file_storage rate_limits pool_tuning storage_tuning monitor store triggers async testing)a

  # Every section, as `?group=` names it.
  @sections ~w(basic masking redaction proxy file_storage rate_limits pool_tuning
               storage_tuning monitor store triggers async tree_views testing)

  # The settings pages and the sections each one edits, in the order they
  # stack and save. The page ids are the tenant page's `?tenants_tab=`.
  @pages [
    {"overview", ~w(basic)},
    {"settings", ~w(proxy)},
    {"privacy", ~w(masking redaction)},
    {"rate_limits", ~w(rate_limits)},
    {"automock", ~w(testing)},
    {"performance", ~w(pool_tuning store triggers async)},
    {"storage", ~w(file_storage storage_tuning)},
    {"display", ~w(monitor tree_views)}
  ]

  # What a save error or the bar calls a section.
  @section_labels %{
    "basic" => "Basic information",
    "masking" => "Data masking",
    "redaction" => "Data redaction",
    "proxy" => "Proxy settings",
    "file_storage" => "Large payload file storage",
    "rate_limits" => "Rate limits",
    "pool_tuning" => "Connection pools",
    "storage_tuning" => "Body size limits",
    "monitor" => "Monitor and search",
    "store" => "Store and cache",
    "triggers" => "Pipeline triggers",
    "async" => "Async runs",
    "tree_views" => "Tree views",
    "testing" => "Auto-mock and staleness"
  }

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

  # Pipeline triggers: the cap on the tenant's trigger runs in flight
  # (`Pipelines.Triggers.Validate`). Never nil: an empty field saves the
  # attribute's default.
  @trigger_fields [:max_trigger_runs]

  # Async steps: the cap on the tenant's async runs in flight on one node
  # (`Pipelines.AsyncRuns`). Never nil, as the triggers cap.
  @async_fields [:max_async_runs]

  # Licensed settings this tab can move back to their free-tier defaults after
  # licensing stopped covering them: event param => {feature, settings section}.
  # The FIELDS come from `Tenant.licensed_settings_gates/0`, never from here.
  # The section only picks the post-save side effects (`"proxy"` clears the
  # tenant's connection pools when the bridging policy changes).
  @resettable_gates %{
    "rate_limiting" => {:rate_limiting, "rate_limits"}
  }

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:page, nil)
      |> assign(:sections, [])
      |> assign(:form_tenant, nil)
      |> assign(:form_data, %{})
      |> assign(:saved_form, %{})
      |> assign(:changed, MapSet.new())
      |> assign(:not_default, MapSet.new())
      |> assign(:show, :all)
      |> assign(:errors, %{})
      |> assign(:reported_dirty, MapSet.new())
      |> assign(:defaults, defaults())
      |> assign(:assistant_filled, nil)
      |> assign(:assistant_refs, MapSet.new())
      |> assign(:body_off_confirm, nil)
      |> assign(:leave_to, nil)

    {:ok, socket}
  end

  # The general defaults with the pools', the storage limits' and the rest.
  defp defaults do
    storage_defaults = %{
      body_max_size_bytes: Defaults.body_max_size_bytes(),
      websocket_max_body_size_bytes: Defaults.websocket_max_body_size_bytes()
    }

    monitor_defaults = %{
      monitor_max_scan_rows: Defaults.monitor_max_scan_rows(),
      search_sort_row_threshold: Defaults.search_sort_row_threshold()
    }

    store_defaults = Map.new(@store_fields, &{&1, apply(Defaults, &1, [])})

    Defaults.all()
    |> Map.merge(Defaults.pool_defaults())
    |> Map.merge(storage_defaults)
    |> Map.merge(monitor_defaults)
    |> Map.merge(store_defaults)
    |> Map.merge(trigger_defaults())
    |> Map.merge(async_defaults())
  end

  @doc "A section's fields as its form shows them, from the stored tenant."
  @spec stored_form(String.t(), Tenant.t()) :: map()
  def stored_form(section, tenant), do: build_section_form_data(section, tenant, %{})

  @doc """
  The fields of a section whose stored value is not what a new tenant has. An
  empty field, and the default typed out, are the default. The name and the
  slug have none.
  """
  @spec not_default(String.t(), Tenant.t()) :: MapSet.t(String.t())
  def not_default("basic", _tenant), do: MapSet.new()

  def not_default(section, tenant) do
    default = stored_form(section, default_tenant())

    for {field, value} <- stored_form(section, tenant),
        canonical(in_force(field, value)) != canonical(in_force(field, default[field])),
        into: MapSet.new(),
        do: field
  end

  @doc "What applies for a field's form value: the default when it is empty and there is one."
  @spec in_force(String.t(), String.t() | [String.t()] | nil) :: String.t() | [String.t()]
  def in_force(field, blank) when blank in [nil, ""] do
    if field in empty_is_default(),
      do: defaults() |> Map.get(String.to_existing_atom(field)) |> to_string(),
      else: ""
  end

  def in_force(_field, value), do: value

  # The fields whose empty box means the default, not "nothing".
  defp empty_is_default do
    Enum.map(
      @pool_tuning_fields ++ @storage_tuning_fields ++ @monitor_fields ++ @store_fields,
      &Atom.to_string/1
    )
  end

  # A tenant as it is created: the attributes' own defaults, under the
  # installation's (`Tenant`'s create applies the same).
  defp default_tenant do
    attributes =
      for %{name: name, default: default} <- ResourceInfo.attributes(Tenant),
          not is_nil(default),
          into: %{},
          do: {name, if(is_function(default, 0), do: default.(), else: default)}

    struct(Tenant, Map.merge(attributes, Defaults.all()))
  end

  @doc "The Store and cache card's fields: `{field, label}`."
  @spec store_field_labels() :: [{String.t(), String.t()}]
  def store_field_labels do
    for spec <- store_field_specs(),
        do: {Atom.to_string(spec.field), "#{spec.label} (#{store_unit_label(spec.unit)})"}
  end

  @doc "The sections, as `?group=` names them."
  @spec sections() :: [String.t()]
  def sections, do: @sections

  @doc "The settings pages, as `?tenants_tab=` names them."
  @spec pages() :: [String.t()]
  def pages, do: Enum.map(@pages, &elem(&1, 0))

  @doc """
  The sections a page edits, in the order it shows and saves them; for a group
  (`TenantShow.Groups`), those of every settings page in it.
  """
  @spec sections_of(String.t()) :: [String.t()]
  def sections_of(page) do
    case List.keyfind(@pages, page, 0) do
      {^page, sections} -> sections
      nil -> page |> Groups.form_pages() |> Enum.flat_map(&sections_of/1)
    end
  end

  @doc "The page that holds `section`."
  @spec page_of(String.t()) :: String.t() | nil
  def page_of(section) do
    Enum.find_value(@pages, fn {page, sections} -> if section in sections, do: page end)
  end

  @doc "What a section is called in a save error."
  @spec section_label(String.t()) :: String.t()
  def section_label(section), do: Map.fetch!(@section_labels, section)

  @doc "The DOM id of a section's card."
  @spec card_id(String.t()) :: String.t()
  def card_id("rate_limits"), do: "rate-limits-card"
  def card_id(section), do: "settings-card-" <> String.replace(section, "_", "-")

  @doc "The DOM id of the page's form (one page shows at a time)."
  @spec form_id() :: String.t()
  def form_id, do: "tenant-settings-form"

  @doc """
  Whether the Rate limits page exists for `tenant`: while licensing covers
  rate limiting, or while the tenant still stores limits that apply after
  it stopped (read-only then, with a reset).
  """
  @spec rate_limits_shown?(Tenant.t()) :: boolean()
  def rate_limits_shown?(tenant) do
    Alternera.Licensing.feature_enabled?(:rate_limiting) or
      lapsed_gate?(tenant, :rate_limiting)
  end

  @impl true
  def update(%{id: id, tenant: tenant, current_user: current_user} = assigns, socket) do
    page = assigns[:page] || socket.assigns.page || "settings"

    socket =
      socket
      |> assign(:id, id)
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:can_edit_slug, can_edit_slug?(current_user))
      # Spool to disk says what it does while the installation's mode is off.
      |> assign(:offline_mode?, DatabaseOfflineMode.enabled?())
      |> assign(:offline_mode_link?, AdminLive.system_pages_open?(current_user))
      |> assign(:leave_to, assigns[:leave_to])
      |> assign(:show, assigns[:show] || :all)
      |> assign(:lapsed_gates, lapsed_gates(tenant))
      |> assign(:masking_access, masking_access?())
      |> assign_mask_pattern_problems(tenant)
      |> sync_form(page, tenant)
      |> once(assigns[:scroll_to], &scroll_to_card/2)
      |> once(assigns[:assistant_fill], &apply_assistant_fill/2)
      |> report_dirty()

    {:ok, socket}
  end

  # A new page starts from the stored values. The same page under a tenant
  # that changed (a save here, a reset, an edit elsewhere) takes the stored
  # values over and keeps the fields the user has changed.
  defp sync_form(socket, page, tenant) do
    %{page: current_page, form_tenant: form_tenant} = socket.assigns

    cond do
      page != current_page ->
        saved = build_page_form_data(page, tenant, socket.assigns.defaults)

        socket
        |> end_assistant_fill()
        |> assign(:page, page)
        |> assign(:sections, sections_of(page))
        |> assign(:form_tenant, tenant)
        |> assign_not_default(page, tenant)
        |> assign(:saved_form, saved)
        |> assign(:form_data, saved)
        |> assign(:errors, %{})
        |> assign(:body_off_confirm, nil)
        |> assign_changed()

      tenant != form_tenant ->
        saved = build_page_form_data(page, tenant, socket.assigns.defaults)
        edits = Map.take(socket.assigns.form_data, MapSet.to_list(socket.assigns.changed))

        socket
        |> assign(:form_tenant, tenant)
        |> assign_not_default(page, tenant)
        |> assign(:saved_form, saved)
        |> assign(:form_data, Map.merge(saved, edits))
        |> assign_changed()

      true ->
        socket
    end
  end

  defp assign_not_default(socket, page, tenant),
    do:
      assign(
        socket,
        :not_default,
        page
        |> sections_of()
        |> Enum.reduce(MapSet.new(), &MapSet.union(&2, not_default(&1, tenant)))
      )

  defp build_page_form_data(page, tenant, defaults) do
    page
    |> sections_of()
    |> Enum.reduce(%{}, &Map.merge(&2, build_section_form_data(&1, tenant, defaults)))
  end

  defp section_fields(section, socket) do
    section
    |> build_section_form_data(socket.assigns.tenant, socket.assigns.defaults)
    |> Map.keys()
  end

  defp assign_changed(socket) do
    %{form_data: form, saved_form: saved} = socket.assigns

    changed =
      for {key, value} <- form,
          Map.has_key?(saved, key),
          canonical(value) != canonical(saved[key]),
          into: MapSet.new(),
          do: key

    assign(socket, :changed, changed)
  end

  # A value as a save would read it: a text box's line endings and
  # trailing blanks, and a chip group's order and empty marker, are not
  # changes.
  defp canonical(nil), do: ""

  defp canonical(value) when is_binary(value),
    do: value |> String.replace("\r\n", "\n") |> String.trim_trailing()

  defp canonical(values) when is_list(values),
    do: values |> Enum.reject(&(&1 == "")) |> Enum.sort()

  defp canonical(value), do: to_string(value)

  # A posted form as the page keeps it: LiveView's `_unused_` markers out and
  # each chip group's empty marker dropped.
  defp normalize(params) do
    params
    |> Enum.reject(fn {name, _value} -> String.starts_with?(name, "_unused_") end)
    |> Map.new(fn
      {name, values} when is_list(values) -> {name, Enum.reject(values, &(&1 == ""))}
      pair -> pair
    end)
  end

  # The tenant page asks before leaving while this is above zero.
  defp report_dirty(socket) do
    changed = socket.assigns.changed

    if changed != socket.assigns.reported_dirty do
      notify_parent({:edited, changed})
      assign(socket, :reported_dirty, changed)
    else
      socket
    end
  end

  defp changed_sections(socket) do
    Enum.filter(socket.assigns.sections, fn section ->
      Enum.any?(section_fields(section, socket), &MapSet.member?(socket.assigns.changed, &1))
    end)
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
    do: reveal_card(socket, section)

  # The `PageSections` hook brings the card into view and keeps it there while
  # the group's other sections load above it.
  defp reveal_card(socket, section),
    do: push_event(socket, "settings:reveal", %{field: nil, card: card_id(section)})

  defp apply_assistant_fill(socket, %{section: section} = fill) do
    tenant = socket.assigns.tenant
    defaults = socket.assigns.defaults

    cond do
      pro_only_section?(section) and not section_feature_enabled?(section) ->
        Logger.warning(
          "[SettingsTab] assistant fill of #{section} refused for tenant #{tenant.id}: not licensed"
        )

        notify_parent({:error, "The assistant's change is to a section licensing does not cover"})
        socket

      section not in socket.assigns.sections ->
        Logger.warning(
          "[SettingsTab] assistant fill of #{section} for tenant #{tenant.id} arrived on " <>
            "the #{socket.assigns.page} page, which does not hold it"
        )

        socket

      true ->
        filled = build_section_form_data(section, struct(tenant, fill.values), defaults)
        fields = fill.values |> Map.keys() |> Enum.map(&Atom.to_string/1)
        before = Map.take(socket.assigns.form_data, fields)

        socket
        |> update(:form_data, &Map.merge(&1, Map.take(filled, fields)))
        |> assign_changed()
        |> assign(:assistant_filled, %{
          section: section,
          label: fill.label,
          fields: fields,
          before: before,
          changes: fill.changes
        })
        |> push_event("assistant:mark_filled", %{form: form_id(), names: fields})
        |> reveal_card(section)
    end
  end

  defp end_assistant_fill(%{assigns: %{assistant_filled: nil}} = socket), do: socket

  defp end_assistant_fill(socket) do
    socket
    |> assign(:assistant_filled, nil)
    |> push_event("assistant:clear_filled", %{form: form_id()})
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
  # The posted keys go into the form as they come, with no allowlist: the
  # form only holds what the user typed. What reaches the tenant is built
  # from known fields alone (`build_section_update_params/2`), so a key the
  # page does not show is never saved.
  def handle_event("update_form", %{"form" => form_params}, socket) do
    {:noreply,
     socket
     |> update(:form_data, &Map.merge(&1, normalize(form_params)))
     |> assign_changed()
     |> report_dirty()}
  end

  def handle_event("update_form", _params, socket), do: {:noreply, socket}

  # Puts the stored values back in every field of the page.
  def handle_event("discard", _params, socket) do
    {:noreply,
     socket
     |> end_assistant_fill()
     |> assign(:form_data, socket.assigns.saved_form)
     |> assign(:errors, %{})
     |> assign(:body_off_confirm, nil)
     |> assign_changed()
     |> report_dirty()}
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
         |> end_assistant_fill()
         |> assign_changed()
         |> report_dirty()}
    end
  end

  def handle_event("save", params, socket) do
    socket =
      case params do
        %{"form" => form_params} ->
          socket
          |> update(:form_data, &Map.merge(&1, normalize(form_params)))
          |> assign_changed()

        _ ->
          socket
      end

    %{tenant: tenant, current_user: current_user} = socket.assigns
    sections = changed_sections(socket)

    cond do
      sections == [] ->
        {:noreply, report_dirty(socket)}

      turns_body_transformations_off?(sections, tenant, socket.assigns.form_data) ->
        confirm_body_transformations_off(socket, tenant, current_user, sections)

      true ->
        {:noreply, save_sections(socket, sections)}
    end
  end

  # The confirmation's Turn off: the save the dialog held back.
  def handle_event("confirm_body_transformations_off", _params, socket) do
    case socket.assigns.body_off_confirm do
      %{sections: sections} ->
        {:noreply,
         socket
         |> assign(:body_off_confirm, nil)
         |> save_sections(sections)}

      nil ->
        {:noreply, socket}
    end
  end

  # The confirmation's Cancel (or Escape): nothing is saved
  # and the form keeps what was typed into it.
  def handle_event("cancel_body_transformations_off", _params, socket) do
    {:noreply, assign(socket, :body_off_confirm, nil)}
  end

  # A write that moves a gated field back to its free-tier default is never
  # gated, so this goes through the same action and actor as a section save and
  # the policy passes. It is only offered (and only honoured) while the feature
  # is unlicensed AND a stored value still differs from its default: those
  # values keep applying on the data plane, and the fields that could change
  # them are not drawn. The feature name is looked up in an allowlist, never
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

  # Fills the section's fields with the installation's defaults; nothing is
  # saved until the page's Save.
  defp load_section_defaults(section, socket) do
    case validate_section(section) do
      {:ok, section_atom} ->
        defaults = Defaults.section(section_atom)
        values = build_default_form_data(section, defaults, socket.assigns.tenant)

        {:noreply,
         socket
         |> update(:form_data, &Map.merge(&1, values))
         |> assign_changed()
         |> report_dirty()}

      :error ->
        Logger.warning("Invalid section requested for load_defaults: #{inspect(section)}")
        {:noreply, socket}
    end
  end

  # A save that turns body transformations off while the tenant has them
  # on: no body step runs after it, so the save asks first.
  defp turns_body_transformations_off?(sections, tenant, form_data) do
    "proxy" in sections and tenant.body_transformations_enabled == true and
      form_data["body_transformations_enabled"] != "true"
  end

  # Holds the save and opens the confirmation when an enabled pipeline has a
  # body step that holds a body; saves at once when none has. A failed read
  # still asks, saying the pipelines could not be listed.
  defp confirm_body_transformations_off(socket, tenant, current_user, sections) do
    case Pipeline.list_enabled_pipelines_by_tenant(tenant.id,
           actor: current_user,
           tenant: tenant.id
         ) do
      {:ok, pipelines} ->
        affected = BodySteps.would_affect(tenant.id, pipelines)

        if map_size(affected) == 0 do
          {:noreply, save_sections(socket, sections)}
        else
          {:noreply,
           assign(socket, :body_off_confirm, %{
             sections: sections,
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
           sections: sections,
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

  # Writes each section on its own, in the page's order, each from the
  # tenant the previous one left. A failure keeps that section's edits and
  # its error; the others are saved.
  defp save_sections(socket, sections) do
    %{form_data: form_data, current_user: current_user} = socket.assigns

    {tenant, saved, errors} =
      Enum.reduce(sections, {socket.assigns.tenant, [], %{}}, fn section,
                                                                 {tenant, saved, errors} ->
        case save_section(tenant, current_user, section, form_data) do
          {:ok, updated} -> {updated, [section | saved], errors}
          {:error, message} -> {tenant, saved, Map.put(errors, section, message)}
        end
      end)

    saved = Enum.reverse(saved)

    if saved != [], do: notify_parent({:tenant_updated, tenant})
    notify_parent(save_message(saved, errors))

    # The saved sections' fields take the stored values (a cap clamped, a
    # blank line dropped); the failed ones keep what the user typed.
    stored = build_page_form_data(socket.assigns.page, tenant, socket.assigns.defaults)
    saved_fields = Enum.flat_map(saved, &Map.keys(build_section_form_data(&1, tenant, %{})))

    socket
    |> assign(:tenant, tenant)
    |> assign(:form_tenant, tenant)
    |> assign_not_default(socket.assigns.page, tenant)
    |> assign(:saved_form, stored)
    |> assign(:form_data, Map.merge(form_data, Map.take(stored, saved_fields)))
    |> assign(:errors, errors)
    |> assign(:lapsed_gates, lapsed_gates(tenant))
    |> then(&if(errors == %{}, do: end_assistant_fill(&1), else: &1))
    |> assign_changed()
    |> report_dirty()
    |> reveal_failed(Enum.find(sections, &is_map_key(errors, &1)))
  end

  # The refused card may be far from where Save was pressed.
  defp reveal_failed(socket, nil), do: socket
  defp reveal_failed(socket, section), do: reveal_card(socket, section)

  defp save_section(tenant, current_user, section, form_data) do
    if pro_only_section?(section) and not section_feature_enabled?(section) do
      Logger.warning(
        "[SettingsTab] save of #{section} refused for tenant #{tenant.id}: not licensed"
      )

      {:error, "This feature requires a PRO license"}
    else
      update_params =
        section |> build_section_update_params(form_data) |> drop_unchanged_slug(tenant)

      case Tenant.update(tenant, update_params, actor: current_user) do
        {:ok, updated_tenant} ->
          Settings.update_tenant_settings(updated_tenant.id, updated_tenant)
          maybe_clear_connection_pools(section, update_params, tenant)
          {:ok, updated_tenant}

        {:error, error} ->
          Logger.error(
            "Failed to update tenant #{tenant.id} section #{section}: #{inspect(error)}"
          )

          {:error, format_changeset_errors(error)}
      end
    end
  end

  # The slug is the installation's: the tenant's update policy lets only a
  # licensed super admin change it (`Policies.SuperAdminCheck`), so anyone
  # else sees the field read-only.
  defp can_edit_slug?(user) do
    Map.get(user, :is_super_admin) == true and
      Alternera.Licensing.feature_enabled?(:super_admin_bypass)
  end

  # A slug the form did not change is not sent, so a save by a tenant admin
  # never names the attribute the policy keeps to super admins.
  defp drop_unchanged_slug(%{slug: slug} = params, %{slug: slug}), do: Map.delete(params, :slug)
  defp drop_unchanged_slug(params, _tenant), do: params

  defp save_message(_saved, errors) when errors == %{}, do: {:success, "Settings saved"}

  defp save_message([], errors) do
    {:error, "Settings not saved: " <> failed_labels(errors) <> ". See the section for why."}
  end

  defp save_message(saved, errors) do
    {:warning,
     "Saved " <>
       Enum.map_join(saved, ", ", &section_label/1) <>
       "; not saved: " <> failed_labels(errors) <> ". See the section for why."}
  end

  defp failed_labels(errors) do
    errors |> Map.keys() |> Enum.sort() |> Enum.map_join(", ", &section_label/1)
  end

  defp reset_gated_fields(socket, tenant, feature, section) do
    update_params = Map.new(gated_fields(feature), &{&1, attribute_default(&1)})

    case Tenant.update(tenant, update_params, actor: socket.assigns.current_user) do
      {:ok, updated_tenant} ->
        # Same refreshes as a section save; the page's other edits stay.
        Settings.update_tenant_settings(updated_tenant.id, updated_tenant)
        maybe_clear_connection_pools(section, update_params, tenant)

        Logger.info("Reset #{feature} settings of tenant #{tenant.id} to their defaults")

        notify_parent({:tenant_updated, updated_tenant})
        notify_parent({:success, reset_success_message(feature)})

        {:noreply,
         socket
         |> assign(:tenant, updated_tenant)
         |> assign(:lapsed_gates, lapsed_gates(updated_tenant))
         |> sync_form(socket.assigns.page, updated_tenant)
         |> report_dirty()}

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

  # The features (of the ones this tab can reset) that licensing no longer
  # covers while the tenant still stores a non-default value for them.
  defp lapsed_gates(tenant) do
    for {_param, {feature, _section}} <- @resettable_gates,
        lapsed_gate?(tenant, feature),
        do: feature
  end

  defp lapsed_gate?(tenant, feature) do
    not Alternera.Licensing.feature_enabled?(feature) and
      Enum.any?(gated_fields(feature), fn field ->
        Alternera.Licensing.sets_non_default?(Tenant, field, Map.get(tenant, field))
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
  # (the page has no control for them, but they are part of the gate).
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
      "allow_filter_on_masked_data" => to_string(tenant.allow_filter_on_masked_data)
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
    %{"name" => tenant.name, "slug" => tenant.slug}
  end

  defp build_section_form_data("masking", tenant, _defaults) do
    %{
      "mask_headers" => Enum.join(tenant.mask_headers || [], "\n"),
      "mask_query_params" => Enum.join(tenant.mask_query_params || [], "\n"),
      "mask_body_patterns" => Enum.join(tenant.mask_body_patterns || [], "\n"),
      "allow_filter_on_masked_data" => to_string(tenant.allow_filter_on_masked_data || false)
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

  defp build_section_form_data("triggers", tenant, _defaults),
    do: whole_number_form_data(@trigger_fields, tenant)

  defp build_section_form_data("async", tenant, _defaults),
    do: whole_number_form_data(@async_fields, tenant)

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
      "mock_staleness_enabled" => to_string(tenant.mock_staleness_enabled != false),
      "pipeline_test_staleness_enabled" =>
        to_string(tenant.pipeline_test_staleness_enabled != false),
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
      "database_outage_policy" => to_string(tenant.database_outage_policy),
      "spool_full_policy" => to_string(tenant.spool_full_policy),
      "ignored_hosts" => Enum.join(tenant.ignored_hosts || [], "\n"),
      "recorded_hosts" => Enum.join(tenant.recorded_hosts || [], "\n"),
      "websocket_close_on_recording_stop" =>
        to_string(tenant.websocket_close_on_recording_stop == true),
      "pipeline_calls_send_traceparent" =>
        to_string(tenant.pipeline_calls_send_traceparent == true),
      "correlation_header" => to_string(tenant.correlation_header),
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

  defp build_section_update_params("basic", params),
    do: %{name: params["name"], slug: params["slug"]}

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
    %{
      recording_mode: safe_to_existing_atom(params["recording_mode"]),
      # A form saved before the radios existed sends nothing; the attribute
      # refuses nil, so the default stands in.
      database_outage_policy: safe_to_existing_atom(params["database_outage_policy"]) || :hold,
      spool_full_policy: safe_to_existing_atom(params["spool_full_policy"]) || :hold,
      ignored_hosts: parse_list_field(params["ignored_hosts"]),
      recorded_hosts: parse_list_field(params["recorded_hosts"]),
      # An unticked box submits nothing, which reads as off.
      websocket_close_on_recording_stop: params["websocket_close_on_recording_stop"] == "true",
      pipeline_calls_send_traceparent: params["pipeline_calls_send_traceparent"] == "true",
      # An empty box is nil: no correlation header.
      correlation_header: params["correlation_header"],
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
      bridge_refusal_action: safe_to_existing_atom(params["bridge_refusal_action"]),
      protocol_bridging: safe_to_existing_atom(params["protocol_bridging"]),
      allowed_protocol_bridges: parse_atom_list_field(params["allowed_protocol_bridges"])
    }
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

  # An empty field saves the default; text that is not a number goes to the
  # resource as typed, which refuses it.
  defp build_section_update_params("triggers", params),
    do: whole_number_params(@trigger_fields, trigger_defaults(), params)

  defp build_section_update_params("async", params),
    do: whole_number_params(@async_fields, async_defaults(), params)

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
      mock_staleness_enabled: params["mock_staleness_enabled"] == "true",
      pipeline_test_staleness_enabled: params["pipeline_test_staleness_enabled"] == "true",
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
  # feature, so the fields are not drawn on unlicensed installs. The page's
  # form still holds their stored values (it merges what is posted over
  # them), so they go into the update only while the feature is licensed —
  # casting one (even as its current value) would trip the
  # ChangingAnyAttribute license gate for a downgraded tenant and block the
  # unrelated testing settings in the same save. Blank fields simply keep
  # their stored value (the attributes are NOT NULL).
  defp staleness_update_params(params) do
    if Alternera.Licensing.feature_enabled?(:advanced_staleness),
      do: staleness_fields_from(params),
      else: %{}
  end

  defp staleness_fields_from(params) do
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
  defp format_changeset_errors(error), do: Alternera.ErrorMessage.human(error)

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

  # A Store and cache default as the field's "default …" note shows it.
  defp format_store_default(value, :bytes) when is_integer(value) and value >= 1024,
    do: size_label(value)

  defp format_store_default(value, unit), do: "#{format_integer(value)} #{store_unit_label(unit)}"

  # A byte count as a setting's default note shows it: an exact KiB, MiB or
  # GiB when it is one, else the plain number of bytes.
  @doc false
  def size_label(bytes) when is_integer(bytes) do
    cond do
      bytes >= 1_073_741_824 and rem(bytes, 1_073_741_824) == 0 ->
        "#{div(bytes, 1_073_741_824)} GiB"

      bytes >= 1_048_576 and rem(bytes, 1_048_576) == 0 ->
        "#{div(bytes, 1_048_576)} MiB"

      bytes >= 1024 and rem(bytes, 1024) == 0 ->
        "#{div(bytes, 1024)} KiB"

      true ->
        "#{format_integer(bytes)} bytes"
    end
  end

  defp rate_kind_label("http"), do: "HTTP"
  defp rate_kind_label("websocket"), do: "WebSocket"

  @rate_windows ~w(second minute hour day week month)

  # A lapsed tenant's stored limits of one kind, read-only.
  defp rate_limits_summary(tenant, kind) do
    @rate_windows
    |> Enum.flat_map(fn window ->
      case Map.get(tenant, String.to_existing_atom("rate_limit_#{kind}_per_#{window}")) do
        nil -> []
        limit -> ["#{format_integer(limit)} per #{window}"]
      end
    end)
    |> case do
      [] -> "No limits set"
      parts -> Enum.join(parts, ", ")
    end
  end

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

  defp masking_access?, do: Alternera.Licensing.feature_enabled?(:masking_access)

  defp pro_only_section?(section) when section in ~w(rate_limits), do: true
  defp pro_only_section?(_), do: false

  # The trigger fields' defaults, the resource's own.
  defp trigger_defaults, do: resource_defaults(@trigger_fields)

  defp async_defaults, do: resource_defaults(@async_fields)

  defp resource_defaults(fields),
    do: Map.new(fields, &{&1, ResourceInfo.attribute(Tenant, &1).default})

  # A card of whole numbers that are never nil (triggers, async).
  defp whole_number_form_data(fields, tenant) do
    Map.new(fields, fn field ->
      {to_string(field), format_pool_setting(Map.get(tenant, field))}
    end)
  end

  # An empty field saves the default; text that is not a number goes to the
  # resource as typed, which refuses it.
  defp whole_number_params(fields, defaults, params) do
    Map.new(fields, fn field ->
      value =
        case params[to_string(field)] do
          blank when blank in [nil, ""] -> Map.fetch!(defaults, field)
          text -> parse_integer_field(text) || text
        end

      {field, value}
    end)
  end

  defp section_feature_enabled?("rate_limits"),
    do: Alternera.Licensing.feature_enabled?(:rate_limiting)

  defp section_feature_enabled?(_), do: true
end
