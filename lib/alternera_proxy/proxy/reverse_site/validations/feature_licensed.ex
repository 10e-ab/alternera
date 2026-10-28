defmodule AlterneraProxy.Proxy.ReverseSite.Validations.FeatureLicensed do
  @moduledoc """
  Fails every `ReverseSite` write action with a
  `ReverseSite.Errors.FeatureNotLicensed` (JSON:API 403
  `feature_not_licensed`) unless the `:reverse_proxy` licensing feature is
  enabled.

  Deliberately a plain (non-`before_action`) validation: it runs
  synchronously while the changeset is being built, which is BEFORE
  `Ash.Policy.Authorizer` ever evaluates policies for the action. This
  means the gate holds even for actors that would otherwise match a
  `bypass` policy (e.g. super-admin) — see the moduledoc on
  `ReverseSite.Errors.FeatureNotLicensed` for why that matters.
  """
  use Ash.Resource.Validation

  alias AlterneraProxy.Proxy.ReverseSite.Errors.FeatureNotLicensed

  @impl true
  def validate(_changeset, _opts, _context) do
    if AlterneraProxy.Licensing.feature_enabled?(:reverse_proxy) do
      :ok
    else
      {:error, FeatureNotLicensed.exception(feature: :reverse_proxy)}
    end
  end
end
