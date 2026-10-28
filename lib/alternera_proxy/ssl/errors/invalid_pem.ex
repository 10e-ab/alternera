defmodule AlterneraProxy.SSL.Errors.InvalidPem do
  @moduledoc """
  Raised when uploaded `AlterneraProxy.SSL.ServerCertificate` material (the
  leaf, a chain element, or the private key) fails to parse as PEM/DER
  (FR-013, contracts/server_certificates_api.md). Renders as JSON:API 422
  `invalid_pem`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "certificate, chain, or key material could not be parsed as PEM"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "invalid_pem",
        title: "InvalidPem",
        detail: Exception.message(error)
      }
    end
  end
end
