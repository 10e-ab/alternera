defmodule AlterneraProxy.SSL.Errors.CertificateInUse do
  @moduledoc """
  Raised when attempting to destroy a `AlterneraProxy.SSL.ServerCertificate`
  that is still referenced by a `AlterneraProxy.Proxy.ReverseSite`
  (specs/026-reverse-proxy-support/data-model.md §3: "Destroy validation:
  refused while referenced by any site"). Renders as JSON:API 409
  `certificate_in_use`.
  """
  use Splode.Error,
    fields: [],
    class: :invalid

  def message(_error) do
    "certificate is still referenced by a reverse site"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 409,
        code: "certificate_in_use",
        title: "CertificateInUse",
        detail: Exception.message(error)
      }
    end
  end
end
