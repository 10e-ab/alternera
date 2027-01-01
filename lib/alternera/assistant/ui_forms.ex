defmodule Alternera.Assistant.UiForms do
  @moduledoc """
  The forms the assistant may fill for the user to check and save (spec 058,
  decisions R4 and R5): the registry behind `propose_form_values`.

  A form is one edit form of the tenant's Configuration tab
  (`AlterneraWeb.TenantShow.SettingsTab`), named
  `tenant_settings.<section>` after the section its Edit button opens. Its
  fields are tenant attributes, named as the form's inputs are.

  **Which fields may be filled is derived, not listed.** Each field belongs
  to one of `Accounts.Tenant.settings_field_groups/0`, and each group has
  the MCP tool that writes it (`update_tenant_<group>`). A field is fillable
  only while that tool is offered to the conversation key at the tenant's
  `assistant_data_access` level and is not in
  `ToolScope.never_for_assistant/0`. The user's Save runs as the user,
  outside ToolScope and `Validations.NotByAssistant`, so this is what keeps a
  fill from reaching what the agent's own tools cannot: the masking group's
  tool is never offered, so `assistant_data_access`, the mask lists and the
  redaction lists are never fillable, without being named here. A tool in
  `ToolScope.needs_card/0` is fillable: the user's Save is the card.

  Values are cast with the attribute's own Ash type and constraints when
  the proposal is made, so an enum value the attribute refuses, or a string
  where a number belongs, is refused in the tool's answer instead of
  failing at the user's Save.
  """

  alias Alternera.Accounts.Tenant
  alias Alternera.Assistant.ToolScope
  alias Ash.Resource.Info, as: ResourceInfo

  @rate_limit_fields ~w(rate_limit_enabled
    rate_limit_http_per_second rate_limit_http_per_minute rate_limit_http_per_hour
    rate_limit_http_per_day rate_limit_http_per_week rate_limit_http_per_month
    rate_limit_websocket_per_second rate_limit_websocket_per_minute
    rate_limit_websocket_per_hour rate_limit_websocket_per_day
    rate_limit_websocket_per_week rate_limit_websocket_per_month)

  # The form's inputs, by section. The Connection Pool form shows
  # `inbound_http2_max_concurrent_streams` disabled, so it is not listed: a
  # fill would land in a control the user cannot change.
  @forms [
    {"basic", "Basic information", ~w(name)},
    {"masking", "Data masking",
     ~w(mask_headers mask_query_params mask_body_patterns allow_filter_on_masked_data
        assistant_data_access)},
    {"redaction", "Data redaction",
     ~w(redaction_enabled redact_headers redact_query_params redact_body_patterns)},
    {"proxy", "Proxy settings",
     ~w(recording_mode database_outage_policy spool_full_policy ignored_hosts recorded_hosts
        websocket_close_on_recording_stop
        pipeline_calls_send_traceparent correlation_header allowed_inbound_protocols allowed_outbound_protocols
        protocol_bridging allowed_protocol_bridges
        retry_policy enable_response_decompression body_inspect_max_bytes
        body_matching_enabled body_transformations_enabled body_match_max_bytes
        spool_threshold_bytes script_cache_max_entries pipeline_error_detail streaming_bridge_h2_to_h1
        streaming_bridge_h1_to_h2 bridge_refusal_action)},
    {"file_storage", "File storage", ~w(save_large_payload_to_file_domains)},
    {"rate_limits", "Rate limiting", @rate_limit_fields},
    {"pool_tuning", "Connection pool",
     ~w(streaming_h1_pool_size http1_pool_timeout_ms http1_idle_timeout_ms
        http2_max_connections_per_host http2_busy_threshold http2_fallback_to_http1
        http2_idle_timeout_ms read_timeout_ms inbound_body_min_rate_bytes_per_sec
        upstream_connect_timeout_ms)},
    {"storage_tuning", "Body storage", ~w(body_max_size_bytes websocket_max_body_size_bytes)},
    {"monitor", "Monitor", ~w(monitor_max_scan_rows search_sort_row_threshold)},
    {"store", "Store and cache",
     ~w(store_default_ttl_seconds store_max_entries store_max_value_bytes store_tenant_max_bytes
        store_tenant_max_entries cache_max_body_bytes cache_spill_threshold_bytes cache_wait_ms)},
    {"tree_views", "Tree views",
     ~w(default_test_organize_by default_pipeline_organize_by default_search_organize_by)}
  ]

  @prefix "tenant_settings."

  @typedoc "One field a proposal changes: its name, and the old and new value as text."
  @type change :: %{field: String.t(), old: String.t(), new: String.t()}

  @typedoc "A checked proposal, before the conversation's server stores it."
  @type prepared :: %{
          form: String.t(),
          section: String.t(),
          label: String.t(),
          values: %{atom() => term()},
          changes: [change()],
          refused: [{String.t(), String.t()}]
        }

  @doc "Every form name, fillable or not (for the tool's description and the tests)."
  @spec names() :: [String.t()]
  def names, do: for({section, _label, _fields} <- @forms, do: @prefix <> section)

  @doc "The `{section, label, fields}` of a form name, or `:error`."
  @spec fetch(String.t()) :: {:ok, {String.t(), String.t(), [String.t()]}} | :error
  def fetch(@prefix <> section) do
    case List.keyfind(@forms, section, 0) do
      nil -> :error
      form -> {:ok, form}
    end
  end

  def fetch(_name), do: :error

  @doc "The MCP tool that writes `field` (a tenant attribute name), or nil."
  @spec tool_for(String.t()) :: atom() | nil
  def tool_for(field) when is_binary(field) do
    Enum.find_value(Tenant.settings_field_groups(), fn {group, _action, fields} ->
      if Enum.any?(fields, &(Atom.to_string(&1) == field)),
        do: :"update_tenant_#{group}"
    end)
  end

  @doc """
  Whether the assistant may fill `field` at the tenant's data-access
  `level`: its tool is offered at that level and never withheld.
  """
  @spec fillable_field?(String.t(), :config_only | :masked | :unmasked) :: boolean()
  def fillable_field?(field, level) do
    case tool_for(field) do
      nil ->
        false

      tool ->
        offered =
          if level == :config_only,
            do: ToolScope.offered(),
            else: ToolScope.offered() ++ ToolScope.traffic_tools()

        tool in offered and tool not in ToolScope.never_for_assistant()
    end
  end

  @doc "The fields of a form the assistant may fill at `level`."
  @spec fillable_fields(String.t(), atom()) :: [String.t()]
  def fillable_fields(name, level) do
    case fetch(name) do
      {:ok, {_section, _label, fields}} -> Enum.filter(fields, &fillable_field?(&1, level))
      :error -> []
    end
  end

  @doc """
  Checks a proposal for `tenant` at `level`: `fields` maps input names to
  the values the agent wants (as JSON decoded them). Each field is either
  accepted, cast with its attribute's type, or refused with a reason.
  `{:error, reason}` when the form is unknown or no field is left.
  """
  @spec prepare(String.t(), map(), struct(), atom()) :: {:ok, prepared()} | {:error, String.t()}
  def prepare(name, fields, tenant, level) when is_map(fields) do
    with {:ok, {section, label, form_fields}} <- fetch_or_error(name) do
      {values, changes, refused} =
        Enum.reduce(fields, {%{}, [], []}, fn {field, value}, {values, changes, refused} ->
          field = to_string(field)

          case check_field(field, value, form_fields, level) do
            {:ok, attribute, cast} ->
              change = %{
                field: field,
                old: display(Map.get(tenant, attribute)),
                new: display(cast)
              }

              {Map.put(values, attribute, cast), [change | changes], refused}

            {:error, reason} ->
              {values, changes, [{field, reason} | refused]}
          end
        end)

      if values == %{} do
        {:error, "No field of #{name} can be filled: " <> describe_refused(refused)}
      else
        {:ok,
         %{
           form: name,
           section: section,
           label: label,
           values: values,
           changes: Enum.sort_by(changes, & &1.field),
           refused: Enum.reverse(refused)
         }}
      end
    end
  end

  def prepare(_name, _fields, _tenant, _level), do: {:error, "fields must be an object"}

  @doc "Refused fields as one line for the agent: `name (reason); …`."
  @spec describe_refused([{String.t(), String.t()}]) :: String.t()
  def describe_refused([]), do: "none"

  def describe_refused(refused),
    do: Enum.map_join(refused, "; ", fn {field, reason} -> "#{field} (#{reason})" end)

  defp fetch_or_error(name) do
    case fetch(name) do
      {:ok, form} ->
        {:ok, form}

      :error ->
        {:error, "Unknown form #{inspect(name)}; the forms are: #{Enum.join(names(), ", ")}"}
    end
  end

  # The field must be one of the form's inputs (checked as a string, so no
  # atom is made from the agent's input) and fillable, and its value must
  # cast to the attribute's type within its constraints.
  defp check_field(field, value, form_fields, level) do
    cond do
      field not in form_fields ->
        {:error, "not a field of this form"}

      not fillable_field?(field, level) ->
        {:error, "the assistant may not fill it"}

      true ->
        cast(String.to_existing_atom(field), value)
    end
  end

  defp cast(attribute, value) do
    %{type: type, constraints: constraints, allow_nil?: allow_nil?} =
      ResourceInfo.attribute(Tenant, attribute)

    with {:ok, cast} <- Ash.Type.cast_input(type, value, constraints),
         {:ok, cast} <- Ash.Type.apply_constraints(type, cast, constraints),
         true <- allow_nil? or not is_nil(cast) do
      {:ok, attribute, cast}
    else
      false -> {:error, "may not be empty"}
      _error -> {:error, "#{inspect(value)} is not a valid value"}
    end
  end

  @doc "A value as the proposal card shows it."
  @spec display(term()) :: String.t()
  def display(nil), do: "(empty)"
  def display([]), do: "(empty)"
  def display(list) when is_list(list), do: Enum.map_join(list, ", ", &display/1)
  def display(value) when is_binary(value), do: value
  def display(value) when is_atom(value) or is_number(value), do: to_string(value)
  def display(value), do: inspect(value)
end
