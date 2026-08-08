defmodule ReactiveProxy.Features do
  @moduledoc """
  Feature flags for enabling/disabling optional features.

  Feature flags are configured in config/config.exs under:

      config :reactive_proxy,
        features: %{
          probes_enabled: true,
          scenarios_enabled: true
        }

  When a feature is disabled:
  - Its UI tab is hidden
  - Related buttons in table views are hidden
  - Schedulers skip execution
  - The feature's dropdown options are hidden in filters
  """

  @doc """
  Returns true if the probes feature is enabled.
  """
  @spec probes_enabled?() :: boolean()
  def probes_enabled? do
    get_feature(:probes_enabled, false)
  end

  @doc """
  Returns true if the scenarios feature is enabled.
  """
  @spec scenarios_enabled?() :: boolean()
  def scenarios_enabled? do
    get_feature(:scenarios_enabled, false)
  end

  @doc """
  Returns true if the observatory feature is enabled.
  """
  @spec observatory_enabled?() :: boolean()
  def observatory_enabled? do
    get_feature(:observatory_enabled, false)
  end

  @doc """
  Returns all feature flags as a map.
  """
  @spec all() :: map()
  def all do
    ReactiveProxy.Licensing.configured_features()
  end

  # Private helper to get a specific feature flag.
  #
  # Reads through `Licensing.configured_features/0` rather than the app env
  # directly so both flag surfaces see the same value — including a test's
  # process-scoped override.
  defp get_feature(key, default) do
    case all() do
      map when is_map(map) -> Map.get(map, key, default)
      list when is_list(list) -> Keyword.get(list, key, default)
      _ -> default
    end
  end
end
