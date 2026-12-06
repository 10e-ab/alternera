defmodule Alternera.Licensing.FeatureNotLicensed do
  @moduledoc """
  The refusal of an action a licensing feature gates, when the feature is
  not enabled for this installation: the JSON:API layer renders it as 403
  `feature_not_licensed` instead of the generic `forbidden` code. Returned
  by a policy `error_message` override (the licensing-gate `policy` block
  on `Alternera.SSL.ProxyClientCertificate`) and by an action that checks
  the licence itself (`Pipelines.ReleaseApi` for a named environment).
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
