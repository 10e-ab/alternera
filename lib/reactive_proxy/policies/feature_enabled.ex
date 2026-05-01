defmodule ReactiveProxy.Policies.FeatureEnabled do
  @moduledoc """
  Ash policy check that returns true when the named licensing feature
  is enabled for the installation.

  Usage:

      policy action_type([:create, :update, :destroy]) do
        forbid_unless {ReactiveProxy.Policies.FeatureEnabled, feature: :variables}
        authorize_if ...
      end
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(opts) do
    "licensing feature #{inspect(opts[:feature])} is enabled"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, _context, opts) do
    # The `:feature` option must be an atom listed in
    # `ReactiveProxy.Licensing.@valid_features`. Unknown atoms raise
    # `ArgumentError` from `Licensing.feature_enabled?/1` when this check
    # is first evaluated — a typo will surface as a hard crash on the
    # first authorization attempt, not a silent deny.
    feature = opts[:feature] || raise ArgumentError, "FeatureEnabled requires :feature option"
    ReactiveProxy.Licensing.feature_enabled?(feature)
  end
end
