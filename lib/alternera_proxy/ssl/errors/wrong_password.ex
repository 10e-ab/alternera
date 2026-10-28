defmodule AlterneraProxy.SSL.Errors.WrongPassword do
  @moduledoc """
  Raised when the `key_password` supplied for an uploaded
  `AlterneraProxy.SSL.UpstreamClientCertificate` private key does not
  decrypt it (FR-019,
  specs/028-upstream-mtls-client/contracts/client_certificates_api.md).
  Renders as JSON:API 422 `wrong_password`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "the supplied key_password did not decrypt the private key"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "wrong_password",
        title: "WrongPassword",
        detail: Exception.message(error)
      }
    end
  end
end
