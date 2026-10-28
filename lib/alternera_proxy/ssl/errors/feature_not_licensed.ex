defmodule AlterneraProxy.SSL.Errors.FeatureNotLicensed do
  @moduledoc """
  Returned via a policy `error_message` override (see the licensing-gate
  `policy` block on `AlterneraProxy.SSL.ServerCertificate`) when a mutating
  action is denied because a licensing feature is not enabled for this
  installation. Replaces the generic `Ash.Error.Forbidden.Policy` so the
  JSON:API layer renders 403 `feature_not_licensed` instead of the generic
  `forbidden` code.
  """
  use Splode.Error,
    fields: [:feature],
    class: :forbidden

  def message(error) do
    "feature #{inspect(error.feature)} is not licensed for this installation"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 403,
        code: "feature_not_licensed",
        title: "FeatureNotLicensed",
        detail: Exception.message(error)
      }
    end
  end
end
