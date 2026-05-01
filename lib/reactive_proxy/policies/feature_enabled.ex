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
    feature = opts[:feature] || raise ArgumentError, "FeatureEnabled requires :feature option"
    ReactiveProxy.Licensing.feature_enabled?(feature)
  end
end
