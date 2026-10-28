defmodule AlterneraProxy.SSL.Errors.CertificateNotYetValid do
  @moduledoc """
  Raised when an uploaded `AlterneraProxy.SSL.UpstreamClientCertificate`
  leaf is not valid YET — its `notBefore` is in the future.

  Refused at upload for the same reason an already-expired certificate is:
  a stored identity is immediately selectable, so a pre-staged certificate
  would be presented to matching upstreams and rejected at request time,
  surfacing as a confusing `client_cert_rejected` instead of a clear
  validation error. Re-upload it once it becomes valid.

  Renders as JSON:API 422 `certificate_not_yet_valid`.
  """
  use Splode.Error,
    fields: [:valid_from],
    class: :invalid

  def message(%{valid_from: %DateTime{} = valid_from}) do
    "the certificate is not valid until #{DateTime.to_iso8601(valid_from)} — " <>
      "upload it once it becomes valid"
  end

  def message(_error) do
    "the certificate is not valid yet (its notBefore is in the future)"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "certificate_not_yet_valid",
        title: "CertificateNotYetValid",
        detail: Exception.message(error)
      }
    end
  end
end
