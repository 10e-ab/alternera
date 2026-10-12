defmodule ReactiveProxy.Plugins.Configuration do
  @moduledoc """
  Replaces a tenant setting for the requests its pipeline matches: the retry
  policy, the read timeout, the outbound protocol, the spool threshold and
  how a large body is recorded.

  Settings hold up to five keys,

      %{"retry_policy" => "safe", "timeout_ms" => 30000, "protocol_preference" => "http1",
        "spool_threshold_bytes" => 262144, "large_body_recording" => "file"}

  read by `Configuration.Overrides`, which keeps the value ranges and the
  2025-10 legacy vocabulary. A value it cannot read is refused on a write
  rather than guessed at. A stored step is loaded leniently (`load/1`): an
  unreadable value or an unknown key is skipped, logged and recorded on the
  step's outcome, and the readable overrides apply.

  The plugin never changes the message. Its request phase hands the parsed
  values to the forwarder as directives; when several steps set the same
  key, the earliest wins. It is gated on its licence feature: the runner
  does not call it on an installation without the feature.
  """

  use ReactiveProxy.Plugin,
    id: "configuration",
    name: "Configuration",
    description:
      "Replaces the tenant's retry policy, read timeout, upstream protocol, spool threshold or large-body recording for the requests the pipeline matches.",
    feature: :configuration_plugin

  alias ReactiveProxy.Plugins.Configuration.Overrides

  # Its overrides apply to the upstream call, decided before it starts.
  @impl true
  def sections, do: [:on_receive]

  @impl true
  def init(settings) when is_map(settings) do
    unknown = settings |> Map.keys() |> Enum.map(&to_string/1) |> Kernel.--(Overrides.keys())

    case {unknown, Overrides.parse(settings)} do
      {[_ | _], _} ->
        {:error, ["Unknown Configuration setting(s): #{Enum.join(unknown, ", ")}"]}

      {[], {overrides, []}} ->
        {:ok, overrides}

      {[], {_overrides, invalid}} ->
        {:error,
         [
           "Unreadable configuration value(s): " <>
             Enum.map_join(invalid, ", ", &Overrides.describe_invalid/1)
         ]}
    end
  end

  def init(_settings), do: {:error, ["Configuration settings must be an object"]}

  # A stored step: an unknown key or an unreadable value is skipped and
  # named, the readable overrides apply. Nothing readable left (and
  # something skipped) is refused, so the step shows unavailable.
  @impl true
  def load(settings) when is_map(settings) do
    unknown = settings |> Map.keys() |> Enum.map(&to_string/1) |> Kernel.--(Overrides.keys())
    {overrides, invalid} = Overrides.parse(settings)

    skipped =
      Enum.map(unknown, &"Unknown Configuration setting: #{&1}") ++
        Enum.map(invalid, &"Unreadable configuration value: #{Overrides.describe_invalid(&1)}")

    if overrides == %{} and skipped != [] do
      {:error, skipped}
    else
      {:ok, overrides, skipped}
    end
  end

  def load(settings), do: init(settings)

  @impl true
  def request(request, overrides, _context),
    do: {:cont, request, %{directives: overrides, summary: %{overrides: overrides}}}

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.ConfigurationEditor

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
      )
    ]
  end

  defp enum_field(key, description) do
    %{
      key: key,
      type: :enum,
      required: false,
      values: Overrides.values(key),
      aliases: Overrides.aliases(key),
      description: description <> " " <> keeps_tenant_setting()
    }
  end

  defp keeps_tenant_setting do
    spellings = for s <- Overrides.no_override(), s != "", do: "`#{s}`"
    "#{Enum.join(spellings, ", ")} or an empty value keep the tenant's setting."
  end

  @impl true
  def describe(settings) do
    case Overrides.parse(settings) do
      {overrides, _invalid} when overrides == %{} ->
        "No overrides"

      {overrides, _invalid} ->
        Overrides.keys()
        |> Enum.flat_map(fn key ->
          case Map.fetch(overrides, String.to_existing_atom(key)) do
            {:ok, value} -> ["#{key} #{Overrides.stored(String.to_existing_atom(key), value)}"]
            :error -> []
          end
        end)
        |> Enum.join(", ")
    end
  end
end
