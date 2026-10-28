defmodule AlterneraProxy.Proxy.ReverseSite.Errors.FeatureNotLicensed do
  @moduledoc """
  Raised (as an Ash changeset error) when a `ReverseSite` write action is
  attempted while the `:reverse_proxy` licensing feature is disabled.

  Rendered as JSON:API `403` with `code: "feature_not_licensed"` — see
  `specs/026-reverse-proxy-support/contracts/reverse_sites_api.md`.

  This is intentionally NOT surfaced via the `Ash.Policy.Authorizer`
  `forbid_unless` policy alone: a `bypass` policy (e.g. super-admin) would
  short-circuit past a policy-only gate, but the licensing gate must hold
  even for super-admin actors. Instead, `ReverseSite.Validations.FeatureLicensed`
  raises this error synchronously while the changeset is being built —
  before authorization ever runs — so it can't be bypassed by any actor.
  """
  use Splode.Error, fields: [:feature], class: :forbidden

  def message(%{feature: feature}) do
    "the #{inspect(feature)} feature is not licensed for this installation"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 403,
        code: "feature_not_licensed",
        title: "FeatureNotLicensed",
        detail: Exception.message(error),
        meta: %{feature: error.feature}
      }
    end
  end
end
