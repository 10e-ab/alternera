defmodule ReactiveProxy.Plugins.Configuration do
  @moduledoc """
  Replaces a tenant setting for the requests its pipeline matches: the retry
  policy, the read timeout and the outbound protocol.

  Settings hold up to three keys,

      %{"retry_policy" => "safe", "timeout_ms" => 30000, "protocol_preference" => "http1"}

  read by `Configuration.Overrides`, which keeps the value ranges and the
  2025-10 legacy vocabulary. A value it cannot read is refused rather than
  guessed at.

  The plugin never changes the message. Its request phase hands the parsed
  values to the forwarder as directives; when several steps set the same
  key, the earliest wins. It is gated on its licence feature: the runner
  does not call it on an installation without the feature.
  """

  use ReactiveProxy.Plugin,
    id: "configuration",
    name: "Configuration",
    description:
      "Replaces the tenant's retry policy, read timeout or upstream protocol for the requests the pipeline matches.",
    feature: :configuration_plugin

  alias ReactiveProxy.Plugins.Configuration.Overrides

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

  @impl true
  def request(request, overrides, _context),
    do: {:cont, request, %{directives: overrides, summary: %{overrides: overrides}}}

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.ConfigurationEditor

  @impl true
  def describe(settings) do
    case Overrides.parse(settings) do
      {overrides, _invalid} when overrides == %{} ->
        "No overrides"

      {overrides, _invalid} ->
        Overrides.keys()
        |> Enum.flat_map(fn key ->
          case Map.fetch(overrides, String.to_existing_atom(key)) do
            {:ok, value} -> ["#{key} #{value}"]
            :error -> []
          end
        end)
        |> Enum.join(", ")
    end
  end
end
