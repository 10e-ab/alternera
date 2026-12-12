defmodule Alternera.SSL.Errors.ClientNotFound do
  @moduledoc """
  Raised when a `Alternera.SSL.ProxyClientCertificate` create references a
  `client_id` that does not exist or belongs to a different tenant —
  deliberately the same error for both, so the API cannot be used to probe
  other tenants' client ids (feature 029,
  contracts/proxy_client_certificates_api.md). Renders as JSON:API 422
  `client_not_found`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "client not found in this tenant"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "client_not_found",
        title: "ClientNotFound",
        detail: Exception.message(error)
      }
    end
  end
end
