defmodule AlterneraProxy.Policies.FeatureEnabled do
  @moduledoc """
  Ash policy check that returns true when the named licensing feature
  is enabled for the installation.

  Usage:

      policy action_type([:create, :update]) do
        forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :variables}
        authorize_if ...
      end

  Deliberately `[:create, :update]`, not `:destroy`: a write that moves a
  gated thing back to its free-tier default (deleting a row the resource
  no longer needs) is never gated, so a tenant whose licence lapsed while
  holding such rows is not locked out of removing them — see
  `AlterneraProxy.Accounts.TenantDeletion`'s `@blockers` and the resources
  listed there (`Variable`, `Environment`, `AuthProfile`,
  `AlterneraProxy.Proxy.ReverseSite`, `AlterneraProxy.SSL.ServerCertificate`)
  for the pattern: `:destroy` gets its own policy with the same role
  requirement but no `forbid_unless`. This does not apply to every
  feature gate — only ones guarding a resource whose rows are also a
  tenant-deletion blocker.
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
    # `AlterneraProxy.Licensing.@valid_features`. Unknown atoms raise
    # `ArgumentError` from `Licensing.feature_enabled?/1` on every call —
    # a typo will surface as a hard crash on the first authorization
    # attempt and continue to crash on every subsequent attempt, not a
    # silent deny.
    feature = Keyword.fetch!(opts, :feature)
    AlterneraProxy.Licensing.feature_enabled?(feature)
  end
end
