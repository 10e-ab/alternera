defmodule AlterneraProxy.SSL.Errors.UnsupportedKeyEncryption do
  @moduledoc """
  Raised when an uploaded `AlterneraProxy.SSL.UpstreamClientCertificate`
  private key uses a PKCS#8 encryption scheme OTP cannot decrypt (e.g.
  the scrypt KDF) even with the correct password (FR-019,
  specs/028-upstream-mtls-client/contracts/client_certificates_api.md).
  Renders as JSON:API 422 `unsupported_key_encryption`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "this key's encryption scheme is not supported; re-encrypt it with " <>
      "`openssl pkcs8 -topk8 -v2 aes256 -in key.pem -out key-out.pem`"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "unsupported_key_encryption",
        title: "UnsupportedKeyEncryption",
        detail: Exception.message(error)
      }
    end
  end
end
