defmodule AlterneraProxy.Features do
  @moduledoc """
  Feature flags for enabling/disabling optional features.

  Feature flags are configured in config/config.exs (all off by default, in
  every environment):

      config :alternera_proxy,
        features: %{
          probes_enabled: false,
          scenarios_enabled: false
        }

  and turned on at runtime with `PROBES_ENABLED=true` / `SCENARIOS_ENABLED=true`
  (config/runtime.exs). Every check reads the flag when it runs, not at
  compile time.

  When a feature is disabled it is unreachable, not just hidden:
  - Its UI tab, buttons and filter options are hidden, and the LiveView
    events and URLs behind them are refused
  - Schedulers skip execution
  - The Ash resources refuse user-facing actors
    (`AlterneraProxy.Policies.FeatureFlagEnabled`), which covers JSON:API
    and MCP; the MCP scenario tools are also dropped from the tool list
  - The scenario webhook answers 404 and imports skip probe tests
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
  Returns true if the Workbench is enabled: the sticky panel of tabs above
  every signed-in page (`AlterneraProxyWeb.WorkbenchLive`), which traces,
  viewers and editors open in instead of their pages' modals. On
  by default through the config; `WORKBENCH_ENABLED=false` turns it off,
  and every page then behaves as before it. The test config keeps it off,
  so the pages' own modals stay covered; the Workbench's tests turn it on.
  A features map without the key (a test that sets its own) is off.
  """
  @spec workbench_enabled?() :: boolean()
  def workbench_enabled? do
    get_feature(:workbench_enabled, false)
  end

  @doc """
  Returns all feature flags as a map.
  """
  @spec all() :: map()
  def all do
    AlterneraProxy.Licensing.configured_features()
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
