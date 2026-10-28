defmodule AlterneraProxy.SSL.Errors.FingerprintAlreadyRegistered do
  @moduledoc """
  Raised when a `AlterneraProxy.SSL.ProxyClientCertificate` upload matches the
  SHA-256 fingerprint of an existing registration — in ANY tenant: fingerprint
  uniqueness is global so a presented client certificate always resolves to
  exactly one proxy user (feature 029, contracts/proxy_client_certificates_api.md).
  Renders as JSON:API 422 `fingerprint_already_registered`.
  """
  use Splode.Error,
    fields: [:fingerprint],
    class: :invalid

  def message(%{fingerprint: fingerprint}) when is_binary(fingerprint) do
    "a certificate with fingerprint #{fingerprint} is already registered"
  end

  def message(_error) do
    "a certificate with this fingerprint is already registered"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "fingerprint_already_registered",
        title: "FingerprintAlreadyRegistered",
        detail: Exception.message(error)
      }
    end
  end
end
