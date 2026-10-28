defmodule AlterneraProxy.SSL.Errors.BrokenChain do
  @moduledoc """
  Raised when an uploaded `AlterneraProxy.SSL.UpstreamClientCertificate`
  chain cannot be linked into a single issuer path rooted at the leaf's
  issuer (data-model.md validation rule 6,
  specs/028-upstream-mtls-client/contracts/client_certificates_api.md).
  Renders as JSON:API 422 `broken_chain`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "the chain certificates could not be linked into a single path from the leaf"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "broken_chain",
        title: "BrokenChain",
        detail: Exception.message(error)
      }
    end
  end
end
