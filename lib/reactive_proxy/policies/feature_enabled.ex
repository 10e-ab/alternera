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
    feature = Keyword.fetch!(opts, :feature)
    "licensing feature #{inspect(feature)} is enabled"
  end

  # No nil-actor guard — this check is actor-agnostic. Authentication is
  # enforced by separate policies; feature availability is the same answer
  # regardless of whether an actor is present.
  @impl Ash.Policy.SimpleCheck
  def match?(_actor, _context, opts) do
    # The `:feature` option must be an atom listed in
    # `ReactiveProxy.Licensing.@valid_features`. Unknown atoms raise
    # `ArgumentError` from `Licensing.feature_enabled?/1` on every call —
    # a typo will surface as a hard crash on the first authorization
    # attempt and continue to crash on every subsequent attempt, not a
    # silent deny.
    feature = Keyword.fetch!(opts, :feature)
    ReactiveProxy.Licensing.feature_enabled?(feature)
  end
end
