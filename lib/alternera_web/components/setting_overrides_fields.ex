defmodule AlterneraWeb.Components.SettingOverridesFields do
  @moduledoc """
  The fields of the fifteen setting overrides `Pipelines.SettingOverrides`
  reads: the Configuration step's proxy settings
  (`PipelinesLive.Plugins.ConfigurationEditor`) and an environment's
  settings (`TenantShow.EnvironmentsTab`). Each field's name is `prefix`,
  a dash and the key's suffix (`fields/0`); `settings_from_params/3` reads
  the params a form sends back into the stored settings.

  Every field is optional: "Use Tenant Default" ("Use Site Default" for
  Server-Timing), or an empty input or list, leaves the key out. A
  timeout or spool threshold that is not a whole number, and a body
  pattern that does not compile, are kept as typed, so the save can name
  them. `scope` picks the wording: `:step` for a Configuration step,
  `:environment` for an environment.
  """

  use Phoenix.Component

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Pipelines.SettingOverrides

  @fields [
    {"retry_policy", "retry-policy"},
    {"timeout_ms", "timeout-ms"},
    {"protocol_preference", "protocol-preference"},
    {"spool_threshold_bytes", "spool-threshold-bytes"},
    {"large_body_recording", "large-body-recording"},
    {"record_exchange", "record-exchange"},
    {"record_execution", "record-execution"},
    {"response_decompression", "response-decompression"},
    {"send_server_timing", "send-server-timing"},
    {"pipeline_calls_send_traceparent", "pipeline-calls-send-traceparent"},
    {"redact_headers", "redact-headers"},
    {"redact_query_params", "redact-query-params"},
    {"redact_request_body", "redact-request-body"},
    {"redact_response_body", "redact-response-body"},
    {"error_detail", "error-detail"}
  ]

  # The fields typed as whole numbers. A value that is not one is kept as
  # typed, and the save names it.
  @integer_fields ["timeout_ms", "spool_threshold_bytes"]

  # The fields typed one entry per line into a textarea and stored as a
  # list of strings.
  @list_fields ~w(redact_headers redact_query_params redact_request_body redact_response_body)

  @doc "Each key with the suffix of its field's id and name."
  @spec fields() :: [{String.t(), String.t()}]
  def fields, do: @fields

  @doc """
  `settings` with the fields of `params` (names `prefix`-suffix) read into
  it: a field not among the params keeps its value, an empty one drops
  its key.
  """
  @spec settings_from_params(map() | nil, map(), String.t()) :: map()
  def settings_from_params(settings, params, prefix) do
    Enum.reduce(@fields, settings || %{}, fn {key, suffix}, acc ->
      case Map.fetch(params, "#{prefix}-#{suffix}") do
        {:ok, value} -> put_setting(acc, key, value)
        :error -> acc
      end
    end)
  end

  defp put_setting(settings, key, value) when value in ["", nil], do: Map.delete(settings, key)

  defp put_setting(settings, key, value) when key in @integer_fields do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> Map.put(settings, key, number)
      _ -> Map.put(settings, key, value)
    end
  end

  defp put_setting(settings, key, value) when key in @list_fields do
    entries =
      value
      |> String.split(~r/\R/)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if entries == [], do: Map.delete(settings, key), else: Map.put(settings, key, entries)
  end

  defp put_setting(settings, key, value), do: Map.put(settings, key, value)

  attr :prefix, :string, required: true, doc: "starts every field's id and name"
  attr :settings, :map, required: true, doc: "the stored settings, as typed"
  attr :scope, :atom, values: [:step, :environment], default: :step
  attr :disabled, :boolean, default: false

  attr :on_change, :any,
    default: "change",
    doc: "each field's own change event, or nil to leave it to the enclosing form's"

  attr :target, :any, default: nil
  attr :header_suggestions, :list, default: []
  attr :query_suggestions, :list, default: []

  @doc "The fifteen fields, in `SettingOverrides.keys/0` order, in a fieldset."
  def fieldset(assigns) do
    {overrides, _invalid} = SettingOverrides.parse(assigns.settings || %{})
    {timeout_min, timeout_max} = SettingOverrides.timeout_bounds()
    {spool_min, spool_max} = SettingOverrides.spool_threshold_bounds()

    assigns =
      assign(assigns,
        overrides: overrides,
        timeout_min: timeout_min,
        timeout_max: timeout_max,
        spool_min: spool_min,
        spool_max: spool_max
      )

    ~H"""
    <fieldset
      id={"#{@prefix}-proxy-settings"}
      disabled={@disabled}
      class="grid grid-cols-1 gap-3 disabled:opacity-60"
    >
      <div>
        <label
          for={"#{@prefix}-retry-policy"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          Retry Policy
        </label>
        <select
          id={"#{@prefix}-retry-policy"}
          name={"#{@prefix}-retry-policy"}
          phx-change={@on_change}
          phx-target={@target}
          class="alternera-input-sm w-full"
        >
          <option value="">Use Tenant Default</option>
          <option value="disabled" selected={@overrides[:retry_policy] == :disabled}>
            Disabled - No retry
          </option>
          <option value="safe" selected={@overrides[:retry_policy] == :safe}>
            Safe - GET/HEAD/OPTIONS/TRACE only
          </option>
          <option value="idempotent" selected={@overrides[:retry_policy] == :idempotent}>
            Idempotent - Safe methods plus PUT/DELETE
          </option>
          <option value="all_methods" selected={@overrides[:retry_policy] == :all_methods}>
            All Methods - Including POST/PATCH (bodyless requests only)
          </option>
        </select>
      </div>

      <div>
        <label
          for={"#{@prefix}-timeout-ms"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          Timeout (milliseconds)
        </label>
        <input
          type="number"
          id={"#{@prefix}-timeout-ms"}
          name={"#{@prefix}-timeout-ms"}
          phx-change={@on_change}
          phx-debounce="300"
          phx-target={@target}
          value={@overrides[:timeout_ms] || as_typed(@settings, "timeout_ms")}
          min={@timeout_min}
          max={@timeout_max}
          placeholder="Leave empty for tenant default"
          class="alternera-input-sm w-full"
        />
      </div>

      <div>
        <label
          for={"#{@prefix}-protocol-preference"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          Protocol Preference
        </label>
        <select
          id={"#{@prefix}-protocol-preference"}
          name={"#{@prefix}-protocol-preference"}
          phx-change={@on_change}
          phx-target={@target}
          class="alternera-input-sm w-full"
        >
          <option value="">Use Tenant Default</option>
          <option value="http1" selected={@overrides[:protocol_preference] == :http1}>
            HTTP/1.1
          </option>
          <option value="http2" selected={@overrides[:protocol_preference] == :http2}>
            HTTP/2
          </option>
        </select>
      </div>

      <div>
        <label
          for={"#{@prefix}-spool-threshold-bytes"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          Spool threshold (bytes)
        </label>
        <input
          type="number"
          id={"#{@prefix}-spool-threshold-bytes"}
          name={"#{@prefix}-spool-threshold-bytes"}
          phx-change={@on_change}
          phx-debounce="300"
          phx-target={@target}
          value={@overrides[:spool_threshold_bytes] || as_typed(@settings, "spool_threshold_bytes")}
          min={@spool_min}
          max={@spool_max}
          step="1024"
          placeholder="Leave empty for tenant default"
          aria-describedby={"#{@prefix}-spool-threshold-bytes-help"}
          class="alternera-input-sm w-full"
        />
        <p
          id={"#{@prefix}-spool-threshold-bytes-help"}
          class="text-xs text-gray-500 dark:text-gray-300 mt-1"
        >
          Above this size, a body {scoped(@scope, "this pipeline holds", "a pipeline holds")} for its body steps is written to the body storage directory instead of kept in memory. At least 65,536 (64&nbsp;KiB); empty uses the tenant's spool threshold.
        </p>
      </div>

      <div>
        <label
          for={"#{@prefix}-large-body-recording"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          Large bodies
        </label>
        <select
          id={"#{@prefix}-large-body-recording"}
          name={"#{@prefix}-large-body-recording"}
          phx-change={@on_change}
          phx-target={@target}
          aria-describedby={"#{@prefix}-large-body-recording-help"}
          class="alternera-input-sm w-full"
        >
          <option value="">Use Tenant Default</option>
          <option
            value="file"
            selected={@overrides[:large_body_recording] == :spill_to_file}
          >
            Record in full to a file
          </option>
          <option value="truncate" selected={@overrides[:large_body_recording] == :truncate}>
            Record the first part only
          </option>
        </select>
        <p
          id={"#{@prefix}-large-body-recording-help"}
          class="text-xs text-gray-500 dark:text-gray-300 mt-1"
        >
          How the exchanges {scoped(@scope, "this pipeline matches", "in this environment")} record a body over the inline threshold. Empty uses the tenant's large-payload file domains. A body recorded in full can be previewed in the pipeline editor.
        </p>
      </div>

      <.boolean_field
        prefix={@prefix}
        suffix="record-exchange"
        label="Record exchange"
        value={@overrides[:record_exchange]}
        on_change={@on_change}
        target={@target}
      >
        Off keeps a served exchange out of the monitor and the exchange table; it is still counted in the metrics. A failed or aborted exchange is recorded anyway.
      </.boolean_field>

      <.boolean_field
        prefix={@prefix}
        suffix="record-execution"
        label="Record execution"
        value={@overrides[:record_execution]}
        on_change={@on_change}
        target={@target}
      >
        Whether {scoped(@scope, "this exchange's", "an exchange's")} pipeline executions are recorded, in place of the compiled pipelines' option. Nothing is recorded while Record exchange is off.
      </.boolean_field>

      <.boolean_field
        prefix={@prefix}
        suffix="response-decompression"
        label="Response decompression"
        value={@overrides[:response_decompression]}
        on_change={@on_change}
        target={@target}
      >
        Whether a compressed response body is recorded decompressed, in place of the tenant's setting. Never changes what is forwarded.
      </.boolean_field>

      <.boolean_field
        prefix={@prefix}
        suffix="send-server-timing"
        label="Add Server-Timing"
        default_label="Use Site Default"
        value={@overrides[:send_server_timing]}
        on_change={@on_change}
        target={@target}
      >
        Whether the proxy adds its timings to the upstream's responses, in place of the reverse site's setting. Has no effect on forward-proxy traffic.
      </.boolean_field>

      <.boolean_field
        prefix={@prefix}
        suffix="pipeline-calls-send-traceparent"
        label="Pipeline call traceparent"
        value={@overrides[:pipeline_calls_send_traceparent]}
        on_change={@on_change}
        target={@target}
      >
        Whether the calls Request steps make{scoped(@scope, " after this step", "")} carry a W3C traceparent, in place of the tenant's setting. A Request step's own Send traceparent choice still decides for that step.
      </.boolean_field>

      <.list_field
        prefix={@prefix}
        suffix="redact-headers"
        label="Redact headers"
        value={as_lines(@settings, "redact_headers")}
        suggestions={@header_suggestions}
        on_change={@on_change}
        target={@target}
      >
        Header names whose values are stored as [REDACTED], added to the tenant's list. Applied even when the tenant's redaction is off.
      </.list_field>

      <.list_field
        prefix={@prefix}
        suffix="redact-query-params"
        label="Redact query parameters"
        value={as_lines(@settings, "redact_query_params")}
        suggestions={@query_suggestions}
        on_change={@on_change}
        target={@target}
      >
        Query parameter names whose values are stored as [REDACTED], added to the tenant's list. Applied even when the tenant's redaction is off.
      </.list_field>

      <.list_field
        prefix={@prefix}
        suffix="redact-request-body"
        label="Redact request body"
        value={as_lines(@settings, "redact_request_body")}
        on_change={@on_change}
        target={@target}
      >
        Regular expressions; every match in the request body is stored as [REDACTED], added to the tenant's body patterns. Applied even when the tenant's redaction is off.
      </.list_field>

      <.list_field
        prefix={@prefix}
        suffix="redact-response-body"
        label="Redact response body"
        value={as_lines(@settings, "redact_response_body")}
        on_change={@on_change}
        target={@target}
      >
        Regular expressions; every match in the response body is stored as [REDACTED], added to the tenant's body patterns. Applied even when the tenant's redaction is off.
      </.list_field>

      <div>
        <label
          for={"#{@prefix}-error-detail"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          Error answer detail
        </label>
        <select
          id={"#{@prefix}-error-detail"}
          name={"#{@prefix}-error-detail"}
          phx-change={@on_change}
          phx-target={@target}
          aria-describedby={"#{@prefix}-error-detail-help"}
          class="alternera-input-sm w-full"
        >
          <option value="">Use Tenant Default</option>
          <option value="none" selected={@overrides[:error_detail] == :none}>
            None - the error's code, a fixed message and the request id
          </option>
          <option value="pipeline" selected={@overrides[:error_detail] == :pipeline}>
            Pipeline - also the pipeline, the step and the error's own message
          </option>
          <option value="full" selected={@overrides[:error_detail] == :full}>
            Full - also the call a Request step made and the upstream's own message
          </option>
        </select>
        <p
          id={"#{@prefix}-error-detail-help"}
          class="text-xs text-gray-500 dark:text-gray-300 mt-1"
        >
          How much the error answer tells when a step{scoped(@scope, " that runs after this one", "")} fails and nothing handles it, in place of the tenant's Pipeline error detail. May be lower or higher than the tenant's.
        </p>
      </div>
    </fieldset>
    """
  end

  # The wording of a step or of an environment; an empty environment
  # wording leaves the phrase out.
  defp scoped(:step, step, _environment), do: step
  defp scoped(:environment, _step, environment), do: environment

  attr :prefix, :string, required: true
  attr :suffix, :string, required: true
  attr :label, :string, required: true
  attr :default_label, :string, default: "Use Tenant Default"
  attr :value, :any, required: true, doc: "the parsed override: true, false or nil"
  attr :on_change, :any, default: nil
  attr :target, :any, default: nil
  slot :inner_block, required: true, doc: "the help line"

  # An On/Off override; the empty value leaves the key out.
  def boolean_field(assigns) do
    ~H"""
    <div>
      <label
        for={"#{@prefix}-#{@suffix}"}
        class="block text-xs font-medium text-gray-700 dark:text-gray-300"
      >
        {@label}
      </label>
      <select
        id={"#{@prefix}-#{@suffix}"}
        name={"#{@prefix}-#{@suffix}"}
        phx-change={@on_change}
        phx-target={@target}
        aria-describedby={"#{@prefix}-#{@suffix}-help"}
        class="alternera-input-sm w-full"
      >
        <option value="">{@default_label}</option>
        <option value="true" selected={@value == true}>On</option>
        <option value="false" selected={@value == false}>Off</option>
      </select>
      <p id={"#{@prefix}-#{@suffix}-help"} class="text-xs text-gray-500 dark:text-gray-300 mt-1">
        {render_slot(@inner_block)}
      </p>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :suffix, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true, doc: "the stored entries, one per line"
  attr :on_change, :any, default: nil
  attr :target, :any, default: nil
  attr :suggestions, :list, default: [], doc: "the entries a line suggests"
  slot :inner_block, required: true, doc: "the help line"

  # A list override, one entry per line; an empty textarea leaves the key out.
  def list_field(assigns) do
    ~H"""
    <div>
      <label
        for={"#{@prefix}-#{@suffix}"}
        class="block text-xs font-medium text-gray-700 dark:text-gray-300"
      >
        {@label}
      </label>
      <.suggest_input
        type="textarea"
        id={"#{@prefix}-#{@suffix}"}
        name={"#{@prefix}-#{@suffix}"}
        value={@value}
        mode="lines"
        suggestions={@suggestions}
        phx-change={@on_change}
        phx-debounce="300"
        phx-target={@target}
        rows="3"
        placeholder="One per line"
        spellcheck="false"
        aria-describedby={"#{@prefix}-#{@suffix}-help"}
        class="alternera-input-sm w-full font-mono"
      />
      <p id={"#{@prefix}-#{@suffix}-help"} class="text-xs text-gray-500 dark:text-gray-300 mt-1">
        {render_slot(@inner_block)}
      </p>
    </div>
    """
  end

  # A stored list as the textarea shows it, one entry per line. It is read
  # from the settings rather than the parsed overrides, so a pattern the
  # parser refused is shown as typed and can be corrected.
  defp as_lines(settings, key) when is_map(settings) do
    case Map.get(settings, key) do
      entries when is_list(entries) -> entries |> Enum.filter(&is_binary/1) |> Enum.join("\n")
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  defp as_lines(_settings, _key), do: ""

  # A number the parser refused is shown as typed, so it can be corrected.
  defp as_typed(settings, key) when is_map(settings) do
    case Map.get(settings, key) do
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  defp as_typed(_settings, _key), do: ""
end
