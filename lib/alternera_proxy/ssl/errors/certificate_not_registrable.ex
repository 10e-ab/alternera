defmodule AlterneraProxy.SSL.Errors.CertificateNotRegistrable do
  @moduledoc """
  Raised when a `AlterneraProxy.SSL.ProxyClientCertificate` upload carries a
  fingerprint that is KNOWN ELSEWHERE: registered live in another tenant, or
  deleted by another tenant (a `AlterneraProxy.SSL.ProxyClientCertificateTombstone`).

  Both cases render as this one error with one message, so the refusal does
  not tell the caller whether the certificate is live or deleted, nor which
  tenant it belongs to, nor echo the fingerprint. A duplicate inside the
  caller's OWN tenant is `FingerprintAlreadyRegistered` instead: that tenant
  already owns the information.

  Renders as JSON:API 422 `certificate_not_registrable`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error), do: "this certificate cannot be registered in this tenant"

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "certificate_not_registrable",
        title: "CertificateNotRegistrable",
        detail: Exception.message(error)
      }
    end
  end
end
