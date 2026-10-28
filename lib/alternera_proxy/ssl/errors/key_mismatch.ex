defmodule AlterneraProxy.SSL.Errors.KeyMismatch do
  @moduledoc """
  Raised when an uploaded private key does not correspond to the leaf
  certificate's public key (FR-013,
  contracts/server_certificates_api.md). Renders as JSON:API 422
  `key_mismatch`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "the provided key does not match the certificate's public key"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "key_mismatch",
        title: "KeyMismatch",
        detail: Exception.message(error)
      }
    end
  end
end
