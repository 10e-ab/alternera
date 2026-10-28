defmodule AlterneraProxy.SSL.Errors.PemRequired do
  @moduledoc """
  Raised when uploaded `AlterneraProxy.SSL.UpstreamClientCertificate`
  material is not PEM-armored at all — e.g. a base64-encoded PKCS#12
  bundle or raw DER (FR-019,
  specs/028-upstream-mtls-client/contracts/client_certificates_api.md).
  Renders as JSON:API 422 `pem_required`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "PEM-encoded certificate/key material is required; convert with " <>
      "`openssl pkcs12 -in bundle.p12 -out bundle.pem -nodes`"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "pem_required",
        title: "PemRequired",
        detail: Exception.message(error)
      }
    end
  end
end
