defmodule ReactiveProxy.Licensing do
  @moduledoc """
  Central licensing module for ReactiveProxy plan checks.

  Phase 1: Reads a simple boolean config flag.
  Phase 2: Will validate JWT license keys (Ed25519).
  """

  @valid_features ~w(
    super_admin_bypass
    multi_tenant
    compiled_rules
    compiled_proxy_users
    protocol_bridging
    rate_limiting
    scheduled_probes
    scheduled_scenarios
    test_staleness
    metrics
    variables
  )a

  @doc """
  Returns `true` if the current installation has a PRO license.
  """
  @spec pro?() :: boolean()
  def pro? do
    Application.get_env(:reactive_proxy, :pro, false)
  end

  @doc """
  Check if a specific feature is enabled.

  Defaults to `pro?()` for all features, but can be overridden
  individually via config for future mid-tier or per-feature licensing.

      config :reactive_proxy, :features, %{compiled_rules: true}
  """
  @spec feature_enabled?(atom()) :: boolean()
  def feature_enabled?(feature) when feature in @valid_features do
    # The guard inlines @valid_features as a literal list at compile time,
    # but the check itself runs at runtime. For dynamic/unknown atoms,
    # the fallback clause below provides a clear error.
    features = Application.get_env(:reactive_proxy, :features, %{})

    value =
      case features do
        map when is_map(map) -> Map.get(map, feature)
        list when is_list(list) -> Keyword.get(list, feature)
        _ -> nil
      end

    case value do
      nil -> pro?()
      val -> val == true
    end
  end

  def feature_enabled?(feature) do
    raise ArgumentError,
          "Unknown feature: #{inspect(feature)}. Valid features: #{inspect(@valid_features)}"
  end
end
