defmodule AlterneraProxy.Policies.FeatureFlagEnabled do
  @moduledoc """
  Ash policy check that is true when a `AlterneraProxy.Features` runtime flag
  is on. The flag is read at authorization time, so flipping the env var and
  restarting (or a test's `Licensing.put_test_override/2`) takes effect
  without recompiling.

  This is the unfinished-feature counterpart of
  `AlterneraProxy.Policies.FeatureEnabled` (which asks licensing): it keeps
  Probes and Scenarios unreachable through JSON:API, MCP and every other
  actor-bearing caller while their flags are off.

      policy always() do
        forbid_unless {AlterneraProxy.Policies.FeatureFlagEnabled, flag: :scenarios_enabled}
        authorize_if always()
      end

  Place it after the system-actor bypass: internal callers (schedulers,
  executors, tenant deletion) are not user-reachable and must keep working.
  A refusal is logged as a warning, unless the check is given `log?: false`:
  a read policy that only narrows what a reader sees asks on every read, and
  its answer is not a refusal.
  """
  use Ash.Policy.SimpleCheck

  require Logger

  @flags [:probes_enabled, :scenarios_enabled]

  @impl Ash.Policy.Check
  def describe(opts) do
    "feature flag #{inspect(Keyword.fetch!(opts, :flag))} is enabled"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, context, opts) do
    flag = Keyword.fetch!(opts, :flag)

    cond do
      enabled?(flag) ->
        true

      Keyword.get(opts, :log?, true) == false ->
        false

      true ->
        Logger.warning(
          "[FeatureFlagEnabled] Refused #{describe_target(context)}: #{inspect(flag)} is off"
        )

        false
    end
  end

  @doc false
  @spec enabled?(atom()) :: boolean()
  def enabled?(:probes_enabled), do: AlterneraProxy.Features.probes_enabled?()
  def enabled?(:scenarios_enabled), do: AlterneraProxy.Features.scenarios_enabled?()

  def enabled?(flag) do
    raise ArgumentError,
          "unknown feature flag #{inspect(flag)}; expected one of #{inspect(@flags)}"
  end

  defp describe_target(%{resource: resource, action: %{name: action}}),
    do: "#{inspect(resource)}.#{action}"

  defp describe_target(%{resource: resource}), do: inspect(resource)
  defp describe_target(_context), do: "request"
end
