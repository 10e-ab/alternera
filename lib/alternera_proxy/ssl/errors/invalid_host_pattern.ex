defmodule AlterneraProxy.SSL.Errors.InvalidHostPattern do
  @moduledoc """
  Raised when `host_patterns` on a
  `AlterneraProxy.SSL.UpstreamClientCertificate` is empty, or contains an
  entry that is neither an exact host nor a `*.suffix` pattern
  (`UpstreamClientCertificateValidation.validate_host_patterns/1`;
  specs/028-upstream-mtls-client/contracts/client_certificates_api.md).
  Renders as JSON:API 422 `invalid_host_pattern`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "host_patterns must be non-empty; each entry must be an exact hostname or a " <>
      "\"*.example.com\" pattern (every host below example.com, at any depth), without a port"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "invalid_host_pattern",
        title: "InvalidHostPattern",
        detail: Exception.message(error)
      }
    end
  end
end
