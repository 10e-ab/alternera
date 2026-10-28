defmodule AlterneraProxy.SSL.Errors.CertificateExpired do
  @moduledoc """
  Raised when an uploaded leaf certificate's `not_after` is already in the
  past at upload time (FR-013, contracts/server_certificates_api.md).
  Renders as JSON:API 422 `certificate_expired`.

  Post-upload expiry does NOT raise this error again — it is only enforced
  at upload time. Serving continues after expiry (surfaced as a UI
  warning instead).
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "certificate has already expired"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "certificate_expired",
        title: "CertificateExpired",
        detail: Exception.message(error)
      }
    end
  end
end
