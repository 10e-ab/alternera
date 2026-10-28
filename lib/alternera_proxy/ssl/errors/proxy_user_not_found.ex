defmodule AlterneraProxy.SSL.Errors.ProxyUserNotFound do
  @moduledoc """
  Raised when a `AlterneraProxy.SSL.ProxyClientCertificate` create references a
  `proxy_user_id` that does not exist or belongs to a different tenant —
  deliberately the same error for both, so the API cannot be used to probe
  other tenants' proxy-user ids (feature 029,
  contracts/proxy_client_certificates_api.md). Renders as JSON:API 422
  `proxy_user_not_found`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "proxy user not found in this tenant"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "proxy_user_not_found",
        title: "ProxyUserNotFound",
        detail: Exception.message(error)
      }
    end
  end
end
