defmodule ReactiveProxy.Licensing do
  @moduledoc """
  Central licensing module for ReactiveProxy plan checks.

  Phase 1: Reads a simple boolean config flag.
  Phase 2: Will validate JWT license keys (Ed25519).
  """

  alias Ash.Resource.Info

  @valid_features ~w(
    super_admin_bypass
    multi_user
    multi_tenant
    compiled_rules
    compiled_proxy_users
    protocol_bridging
    rate_limiting
    scheduled_probes
    scheduled_scenarios
    advanced_staleness
    test_staleness
    metrics
    variables
    reverse_proxy
    version_history
    auth_profiles
    advanced_retention
  )a

  # Features enabled by default even on the free tier. They keep their flag —
  # the atom, every `feature_enabled?/1` call site, and the config override — so
  # they can be re-gated later by simply removing them from this list. Absent an
  # explicit `config :reactive_proxy, :features` override, they are always on
  # (their fallback is `true` instead of `pro?()`).
  @free_features ~w(
    test_staleness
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

  Defaults to `pro?()`, except for `@free_features` which default to `true`
  (enabled on the free tier). Either default can be overridden individually via
  config for mid-tier or per-feature licensing.

      config :reactive_proxy, :features, %{compiled_rules: true}

  ⚠️ Do NOT call this from a supervisor `init/1` — supervisor inits re-run
  on every restart, so a licensing check there sits on the data plane's
  restart path (a future implementation that can raise or block would make
  the tree unstartable, and a runtime env flip silently changes the child
  set mid-run). Use `feature_enabled_at_boot?/1` in supervisors instead.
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
      nil -> feature in @free_features or pro?()
      val -> val == true
    end
  end

  def feature_enabled?(feature) do
    raise ArgumentError,
          "Unknown feature: #{inspect(feature)}. Valid features: #{inspect(@valid_features)}"
  end

  @doc """
  Returns `true` when `value` differs from the declared default of `field` on
  the given Ash resource.

  License gates use this to let writes that move a field *back to* its
  free-tier default (nil / false / `:any` / …) through even when the feature is
  disabled — otherwise a downgraded install would be locked into licensed
  settings it can no longer change. Every install starts at the attribute
  defaults, so "attribute default" and "free-tier default" are the same value.

  Zero-arity function defaults (e.g. the config-backed per-table retention
  defaults) are evaluated so a write that equals the *current* default still
  counts as revert-to-default and stays allowed after a license lapse. This is
  no weaker than the literal-default case: a non-deterministic default simply
  never compares equal, so the gate keeps applying. Unknown fields and
  higher-arity defaults (which can't be evaluated without a changeset context)
  conservatively count as non-default, i.e. the gate applies.
  """
  @spec sets_non_default?(module(), atom(), term()) :: boolean()
  def sets_non_default?(resource, field, value) do
    case Info.attribute(resource, field) do
      %{default: default} when is_function(default, 0) -> value != default.()
      %{default: default} when not is_function(default) -> value != default
      _ -> true
    end
  end

  @boot_snapshot_key {__MODULE__, :boot_features}

  @doc """
  Snapshots `feature_enabled?/1` for every feature into `persistent_term`.
  Called once from `ReactiveProxy.Application.start/2`.
  """
  @spec snapshot_features_at_boot() :: :ok
  def snapshot_features_at_boot do
    snapshot = Map.new(@valid_features, &{&1, feature_enabled?(&1)})
    :persistent_term.put(@boot_snapshot_key, snapshot)
  end

  @doc """
  Boot-time snapshot of `feature_enabled?/1`, for supervisor `init/1` paths:
  stable across supervisor restarts and guaranteed not to raise or block.
  Falls back to the live check when no snapshot exists (standalone/test
  starts).
  """
  @spec feature_enabled_at_boot?(atom()) :: boolean()
  def feature_enabled_at_boot?(feature) when feature in @valid_features do
    case :persistent_term.get(@boot_snapshot_key, nil) do
      nil -> feature_enabled?(feature)
      snapshot -> Map.fetch!(snapshot, feature)
    end
  end
end
