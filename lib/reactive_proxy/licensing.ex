defmodule ReactiveProxy.Licensing do
  @moduledoc """
  Central licensing module for ReactiveProxy plan checks.

  Phase 1: Reads a simple boolean config flag.
  Phase 2: Will validate JWT license keys (Ed25519).
  """

  alias Ash.Resource.Info

  # Test-only, compile-time gated. Lets a test scope a `:features` / `:pro`
  # override to its own process tree (process dictionary + `$callers`, so
  # LiveView and Task children inherit it) instead of mutating the global
  # application env — mutating the global env is what forces those modules to
  # `async: false`, and the serial tail of `mix test` is dominated by them.
  # Enabled by `config :reactive_proxy, :licensing_test_overrides, true` in
  # config/test.exs; everywhere else the lookup compiles down to `nil` and the
  # setters raise, so there is no runtime cost and no way to reach it in prod.
  @test_overrides Application.compile_env(:reactive_proxy, :licensing_test_overrides, false)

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
    secure_ingress
    secure_relay
    version_history
    auth_profiles
    advanced_retention
  )a

  # Features enabled by default even on the free tier. They keep their flag —
  # the atom, every `feature_enabled?/1` call site, and the config override — so
  # they can be re-gated later by simply removing them from this list. Absent an
  # explicit `config :reactive_proxy, :features` override, they are always on
  # (their fallback is `true` instead of `pro?()`).
  #
  # `secure_ingress` (TLS + client-certificate auth on the proxy port) is free
  # deliberately: paywalling it would push unlicensed installs into sending
  # `Proxy-Authorization` passwords in cleartext. The companion relay that
  # rides the same TLS leg is licensed separately as `secure_relay` — that is
  # the fleet-scale capability, and it is gated where the relay is named (the
  # `rpsr/1` ALPN token, `Proxy.SecureIngress`), not on the transport.
  @free_features ~w(
    test_staleness
    secure_ingress
  )a

  @doc """
  Returns `true` if the current installation has a PRO license.
  """
  @spec pro?() :: boolean()
  def pro? do
    pro_config()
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
    features = features_config()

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

  @doc """
  The effective `:features` configuration, honouring a test's process-scoped
  override. `ReactiveProxy.Features` reads through this so both flag surfaces
  agree.
  """
  @spec configured_features() :: map() | keyword()
  def configured_features, do: features_config()

  if @test_overrides do
    @features_pdict_key :reactive_proxy_features_override
    @pro_pdict_key :reactive_proxy_pro_override

    @doc """
    Test-only. Scopes a licensing override to the calling process and to every
    process that lists it in `$callers` (LiveView processes, `Task`s, Ash's
    async work). Use it from a test's `setup` instead of
    `Application.put_env(:reactive_proxy, :features | :pro, …)` so the module
    can stay `async: true`.

        Licensing.put_test_override(:features, %{reverse_proxy: true})
        Licensing.put_test_override(:pro, false)

    No teardown is needed: the override lives in the test process's dictionary
    and dies with it. Only compiled when
    `config :reactive_proxy, :licensing_test_overrides, true` (config/test.exs).
    """
    @spec put_test_override(:features | :pro, map() | boolean()) :: :ok
    def put_test_override(:features, features) when is_map(features) or is_list(features) do
      Process.put(@features_pdict_key, features)
      :ok
    end

    def put_test_override(:pro, value) when is_boolean(value) do
      Process.put(@pro_pdict_key, value)
      :ok
    end

    @doc """
    Test-only. Drops an override placed by `put_test_override/2`, restoring the
    global application-env value for the calling process.
    """
    @spec delete_test_override(:features | :pro) :: :ok
    def delete_test_override(:features), do: drop(@features_pdict_key)
    def delete_test_override(:pro), do: drop(@pro_pdict_key)

    defp drop(key) do
      Process.delete(key)
      :ok
    end

    defp features_config do
      case test_override(@features_pdict_key) do
        {:ok, value} -> value
        nil -> Application.get_env(:reactive_proxy, :features, %{})
      end
    end

    defp pro_config do
      case test_override(@pro_pdict_key) do
        {:ok, value} -> value
        nil -> Application.get_env(:reactive_proxy, :pro, false)
      end
    end

    # `nil` means "no override in this process tree" — distinct from an
    # override whose value is `false`, hence the `{:ok, value}` wrapper.
    defp test_override(key) do
      case Process.get(key, :__no_override__) do
        :__no_override__ -> caller_override(key, Process.get(:"$callers", []))
        value -> {:ok, value}
      end
    end

    defp caller_override(_key, []), do: nil

    defp caller_override(key, [pid | rest]) do
      with {:dictionary, dict} <- Process.info(pid, :dictionary),
           {^key, value} <- List.keyfind(dict, key, 0) do
        {:ok, value}
      else
        _ -> caller_override(key, rest)
      end
    end
  else
    @spec put_test_override(:features | :pro, map() | boolean()) :: no_return()
    def put_test_override(_kind, _value) do
      raise "Licensing test overrides are only available when :licensing_test_overrides is set"
    end

    @spec delete_test_override(:features | :pro) :: no_return()
    def delete_test_override(_kind) do
      raise "Licensing test overrides are only available when :licensing_test_overrides is set"
    end

    defp features_config, do: Application.get_env(:reactive_proxy, :features, %{})
    defp pro_config, do: Application.get_env(:reactive_proxy, :pro, false)
  end
end
