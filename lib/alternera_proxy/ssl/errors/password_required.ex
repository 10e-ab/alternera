defmodule AlterneraProxy.SSL.Errors.PasswordRequired do
  @moduledoc """
  Raised when an uploaded `AlterneraProxy.SSL.UpstreamClientCertificate`
  private key is encrypted but no `key_password` argument was given
  (FR-019,
  specs/028-upstream-mtls-client/contracts/client_certificates_api.md).
  Renders as JSON:API 422 `password_required`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "the private key is password-protected; supply key_password"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "password_required",
        title: "PasswordRequired",
        detail: Exception.message(error)
      }
    end
  end
end
