defmodule AlterneraProxy.Plugins.Configuration do
  @moduledoc """
  Replaces or adds to a tenant setting for the requests its pipeline
  matches: the retry policy, the read timeout, the outbound protocol, the
  spool threshold, how a large body is recorded, whether the exchange and
  its pipeline executions are recorded, whether its response body is
  recorded decompressed, whether its Request steps' calls carry a
  `traceparent`, what is redacted before it is stored, and how much a
  failed exchange's error answer tells (`error_detail`). It also replaces
  a reverse site's `send_server_timing`, and says when the runner builds
  a body's JSON index (`request_body_index`, `response_body_index`).

  Settings hold up to seventeen keys,

      %{"retry_policy" => "safe", "timeout_ms" => 30000, "protocol_preference" => "http1",
        "spool_threshold_bytes" => 262144, "large_body_recording" => "file",
        "record_exchange" => true, "record_execution" => false,
        "response_decompression" => true, "send_server_timing" => false,
        "pipeline_calls_send_traceparent" => true, "redact_headers" => ["x-api-key"],
        "redact_query_params" => ["sig"], "redact_request_body" => ["secret=\\w+"],
        "redact_response_body" => [], "error_detail" => "pipeline",
        "request_body_index" => "always", "response_body_index" => "off"}

  read by `Configuration.Overrides`, which keeps the value ranges and the
  2025-10 legacy vocabulary. A value it cannot read is refused on a write
  rather than guessed at. A stored step is loaded leniently (`load/1`): an
  unreadable value or an unknown key is skipped, logged and recorded on the
  step's outcome, and the readable overrides apply.

  The plugin is written as `call/3` and writes nothing: it answers the
  parsed values as directives (`{:ok, [], summary, %{directives: …}}`),
  which the forwarder and the recorder read; when several steps set the
  same key, the last to set it wins (in nested pipelines, the innermost),
  except the four redaction lists, which are unioned, and the two index
  keys, where `always` wins over `off`
  (`Pipelines.Runner.merge_directives/1`).

  The plugin runs in every edition; its seventeen proxy keys are licensed
  apart, by the `:configuration_plugin` feature on each of their schema
  fields. Without the feature a step may set only `plugins`: the write
  path refuses a proxy key a step being written sets
  (`Pipelines.FlowCheck`; a stored step's may stay), the editor shows
  them read-only, and `call/3` passes on only `plugin_settings`.
  """

  use AlterneraProxy.Plugin,
    id: "configuration",
    name: "Configuration",
    description:
      "Replaces the tenant's retry policy, read timeout, upstream protocol, spool threshold, large-body recording, recording, response decompression, pipeline call traceparent or error answer detail, adds to its redaction, or replaces a reverse site's Server-Timing, for the requests the pipeline matches, and sets other plugins' settings."

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Plugins.Configuration.Overrides
  alias AlterneraProxy.Plugins.Configuration.PluginSettings

  @keys Overrides.keys() ++ ["plugins"]

  # Its overrides apply to the upstream call, decided before it starts.
  @impl true
  def sides, do: [:request]

  @impl true
  def init(settings) when is_map(settings) do
    unknown = settings |> Map.keys() |> Enum.map(&to_string/1) |> Kernel.--(@keys)
    {plugins, refused} = PluginSettings.parse(plugins_of(settings))

    case {unknown, Overrides.parse(settings), refused} do
      {[_ | _], _, _} ->
        {:error, ["Unknown Configuration setting(s): #{Enum.join(unknown, ", ")}"]}

      {[], {overrides, []}, []} ->
        {:ok, with_plugins(overrides, plugins)}

      {[], {_overrides, []}, refused} ->
        {:error, refused}

      {[], {_overrides, invalid}, refused} ->
        {:error,
         [
           "Unreadable configuration value(s): " <>
             Enum.map_join(invalid, ", ", &Overrides.describe_invalid/1)
         ] ++ refused}
    end
  end

  def init(_settings), do: {:error, ["Configuration settings must be an object"]}

  # A stored step: an unknown key or an unreadable value is skipped and
  # named, the readable overrides apply. Nothing readable left (and
  # something skipped) is refused, so the step shows unavailable.
  @impl true
  def load(settings) when is_map(settings) do
    unknown = settings |> Map.keys() |> Enum.map(&to_string/1) |> Kernel.--(@keys)
    {overrides, invalid} = Overrides.parse(settings)
    {plugins, refused} = PluginSettings.parse(plugins_of(settings))

    skipped =
      Enum.map(unknown, &"Unknown Configuration setting: #{&1}") ++
        Enum.map(invalid, &"Unreadable configuration value: #{Overrides.describe_invalid(&1)}") ++
        refused

    if overrides == %{} and plugins == %{} and skipped != [] do
      {:error, skipped}
    else
      {:ok, with_plugins(overrides, plugins), skipped}
    end
  end

  def load(settings), do: init(settings)

  defp plugins_of(settings), do: Map.get(settings, "plugins", Map.get(settings, :plugins))

  # The plugins' values go out as the `plugin_settings` directive, which
  # the runner fills into their steps (`Pipelines.Runner.Fill`).
  defp with_plugins(overrides, plugins) when plugins == %{}, do: overrides
  defp with_plugins(overrides, plugins), do: Map.put(overrides, :plugin_settings, plugins)

  # It reads and writes nothing, so it runs in the request head (its
  # side's), and hands its overrides on as directives. Without the licence
  # feature only the other plugins' settings go on; the proxy keys a stored
  # step holds are named in the summary and not applied.
  @impl true
  def call(_inputs, overrides, _context) do
    if Licensing.feature_enabled?(Overrides.feature()) do
      {:ok, [], %{overrides: overrides}, %{directives: overrides}}
    else
      kept = Map.take(overrides, [:plugin_settings])
      unlicensed = overrides |> Map.delete(:plugin_settings) |> Map.keys() |> Enum.sort()
      summary = if unlicensed == [], do: %{}, else: %{unlicensed: unlicensed}
      {:ok, [], Map.put(summary, :overrides, kept), %{directives: kept}}
    end
  end

  @impl true
  def editor, do: {:builtin, :configuration}

  # Every key is optional: an absent one, or one holding a "use the tenant
  # setting" spelling (`Overrides.no_override/0`), leaves the tenant's value.
  @impl true
  def settings_schema do
    {min, max} = Overrides.timeout_bounds()
    {spool_min, spool_max} = Overrides.spool_threshold_bounds()

    [
      enum_field(
        "retry_policy",
        "Replaces the tenant's `retry_policy`: which requests the proxy retries after a connection error."
      ),
      %{
        key: "timeout_ms",
        type: :integer,
        required: false,
        range: {min, max},
        description:
          "Replaces the tenant's `read_timeout_ms`: the longest wait between two chunks of data from the upstream, in milliseconds. A string of digits is read as the number. " <>
            keeps_tenant_setting()
      },
      enum_field(
        "protocol_preference",
        "Replaces the tenant's `outbound_protocol_preference`: the protocol the proxy prefers on its connections to the upstream."
      ),
      %{
        key: "spool_threshold_bytes",
        type: :integer,
        required: false,
        range: {spool_min, spool_max},
        description:
          "Replaces the tenant's `spool_threshold_bytes`: above it, a body a pipeline holds for its body steps is written to the body storage directory while they run, instead of kept in memory. In bytes; a string of digits is read as the number. " <>
            keeps_tenant_setting()
      },
      enum_field(
        "large_body_recording",
        "Replaces the tenant's `save_large_payload_to_file_domains` for the requests the pipeline matches: how the exchange records a request or response body over the inline threshold. `file` keeps it in full in the body storage directory, `truncate` keeps only its first inline-threshold bytes."
      ),
      enum_field(
        "record_exchange",
        "Whether the exchange is recorded, in place of the tenant's recording. `false` keeps a served exchange out of the monitor and the exchange table (it is still counted in the metrics); an exchange that failed or was aborted is recorded anyway. `on`/`yes` and `off`/`no` are read as `true` and `false`."
      ),
      enum_field(
        "record_execution",
        "Replaces the compiled pipelines' `record_execution` option (on for interpreted pipelines): whether the exchange's pipeline executions are recorded. Nothing is recorded when the exchange is not."
      ),
      enum_field(
        "response_decompression",
        "Replaces the tenant's `enable_response_decompression`: whether the exchange's compressed response body is recorded decompressed. It changes only what is recorded, never what is forwarded."
      ),
      enum_field(
        "send_server_timing",
        "Replaces the reverse site's `send_server_timing`: whether the proxy adds its `Server-Timing` header to the response the upstream sends. It has no effect on the forward path, and an answer a pipeline gives carries none.",
        "the site"
      ),
      enum_field(
        "pipeline_calls_send_traceparent",
        "Replaces the tenant's `pipeline_calls_send_traceparent`: whether the calls the exchange's Request steps make after this step carry a W3C `traceparent`. A Request step's own `trace_context` of `send` or `off` still decides for that step."
      ),
      list_field(
        "redact_headers",
        "Header names added to the tenant's `redact_headers` for the exchange: their values are stored as the redaction marker, in the request and response headers and every copy the exchange keeps. Applied even when the tenant's redaction is off."
      ),
      list_field(
        "redact_query_params",
        "Query parameter names added to the tenant's `redact_query_params` for the exchange, in its URL, query parameters and every copy it keeps. Applied even when the tenant's redaction is off."
      ),
      list_field(
        "redact_request_body",
        "Regular expressions added to the tenant's `redact_body_patterns` for the exchange's request body only: every match is stored as the redaction marker. Each must compile. Applied even when the tenant's redaction is off."
      ),
      list_field(
        "redact_response_body",
        "Regular expressions added to the tenant's `redact_body_patterns` for the exchange's response body only. Each must compile. Applied even when the tenant's redaction is off."
      ),
      enum_field(
        "error_detail",
        "Replaces the tenant's `pipeline_error_detail` for the answer the exchange sends when a pipeline step that runs after this one fails and nothing handles it: `none` names nothing internal, `pipeline` adds the pipeline and step, `full` also the call a Request step made and the upstream's own message. It may be lower or higher than the tenant's. An On error or a catch that reads `error.answer` sees the answer at this level."
      ),
      index_field(
        "request_body_index",
        "When the request body's JSON index is built: at the first path read (empty, `auto`), before the first body step (`always`), never (`off`)."
      ),
      index_field("response_body_index", "As `request_body_index`, for the response body."),
      %{
        key: "plugins",
        type: :map,
        required: false,
        configurable: false,
        description:
          "Settings of other plugins for the requests the pipeline matches: an object of plugin ids, each an object of that plugin's configurable settings. A step of that plugin that leaves such a setting empty runs with the value of the last Configuration step that ran before it, an inner pipeline's over an outer one's. A value holds text and `{{NAME}}` or `{{secret.NAME}}` references, never a `${…}` template. A plugin's entry may also hold `step_defaults`, any installed plugin's: `on_error` (`fail` or `continue`) and `timeout_ms` (1 to 600000), written into a step of that plugin when one is added to this pipeline; they never change a step that exists, and nothing reads them when a request runs."
      }
    ]
    # Configuration sets other plugins' settings, never its own.
    |> Enum.map(&Map.put(&1, :configurable, false))
    # The proxy keys are licensed apart; `plugins` is in every edition.
    |> Enum.map(fn
      %{key: "plugins"} = field -> field
      field -> Map.put(field, :feature, Overrides.feature())
    end)
  end

  defp enum_field(key, description, owner \\ "the tenant") do
    %{
      key: key,
      type: :enum,
      required: false,
      values: Overrides.values(key),
      aliases: Overrides.aliases(key),
      description: description <> " " <> keeps_setting(owner)
    }
  end

  # Lists add to the tenant's, so an empty one keeps the tenant's alone.
  # Across pipelines they are unioned, not first-wins.
  defp list_field(key, description) do
    %{
      key: key,
      type: :list,
      item: :string,
      required: false,
      description:
        description <>
          " A single string is read as a one-entry list; an empty list adds nothing to the tenant's setting. The lists of every matched pipeline are combined."
    }
  end

  defp keeps_tenant_setting, do: keeps_setting("the tenant")

  defp index_field(key, description) do
    %{
      key: key,
      type: :enum,
      required: false,
      values: Overrides.values(key),
      aliases: Overrides.aliases(key),
      description: description
    }
  end

  defp keeps_setting(owner) do
    spellings = for s <- Overrides.no_override(), s != "", do: "`#{s}`"
    "#{Enum.join(spellings, ", ")} or an empty value keep #{owner}'s setting."
  end

  @impl true
  def describe(settings) do
    {overrides, _invalid} = Overrides.parse(settings)
    {plugins, _refused} = PluginSettings.parse(plugins_of(settings))

    own =
      Enum.flat_map(Overrides.keys(), fn key ->
        case Map.fetch(overrides, String.to_existing_atom(key)) do
          {:ok, value} -> ["#{key} #{describe_value(key, value)}"]
          :error -> []
        end
      end)

    case own ++
           PluginSettings.describe(plugins, PluginSettings.step_defaults(plugins_of(settings))) do
      [] -> "No overrides"
      parts -> Enum.join(parts, ", ")
    end
  end

  # The plugins' values take references, each of the kind its field
  # allows (`templates/1` comes from these): the save checks them. They
  # carry no label, so the `${…}` check of `exchange_templates/1` leaves
  # them to `PluginSettings`, which refuses one.
  @impl true
  def signature(settings, derived) when is_map(settings) do
    {plugins, _refused} = PluginSettings.parse(plugins_of(settings))

    templates =
      for {text, kind, at} <- PluginSettings.templates(plugins),
          do: %{text: text, at: ["plugins" | at], secrecy: kind, label: nil}

    %{derived | templates: derived.templates ++ templates}
  end

  def signature(_settings, derived), do: derived

  defp describe_value(key, value) when is_list(value) do
    noun = if key in ~w(redact_request_body redact_response_body), do: "pattern", else: "name"
    "#{length(value)} #{noun}#{if length(value) == 1, do: "", else: "s"}"
  end

  defp describe_value(key, value), do: Overrides.stored(String.to_existing_atom(key), value)

  # It fails with no type of its own: what is wrong with its settings the
  # save refuses, and what it cannot do when it runs it skips.
  @impl true
  def raises(_settings), do: []
end
