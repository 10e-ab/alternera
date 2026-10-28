defmodule AlterneraProxy.SSL.Errors.CertificateGenerationFailed do
  @moduledoc """
  Raised when certificate minting itself fails — the `openssl` toolchain is
  unavailable, exits non-zero, or the work directory cannot be created.

  This is an internal fault rather than bad input (bad input surfaces as
  `InvalidSubject` or `TenantCaUnavailable`), so it renders as JSON:API
  500 `certificate_generation_failed`. The underlying reason is logged by
  `AlterneraProxy.SSL.LeafCertificateMinter`.
  """
  use Splode.Error,
    fields: [:reason],
    class: :unknown

  def message(_error) do
    "certificate generation failed — see the server logs for details"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 500,
        code: "certificate_generation_failed",
        title: "CertificateGenerationFailed",
        detail: Exception.message(error)
      }
    end
  end
end
