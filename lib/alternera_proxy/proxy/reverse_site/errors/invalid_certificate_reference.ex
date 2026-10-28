defmodule AlterneraProxy.Proxy.ReverseSite.Errors.InvalidCertificateReference do
  @moduledoc """
  Raised when a `ReverseSite`'s `server_certificate_id` does not resolve to a
  `AlterneraProxy.SSL.ServerCertificate` owned by the same tenant (missing,
  deleted, or belonging to another tenant).

  Rendered as JSON:API `422` with `code: "invalid_certificate_reference"`.
  """
  use Splode.Error, fields: [:server_certificate_id], class: :invalid

  def message(%{server_certificate_id: id}) do
    "server_certificate_id #{inspect(id)} does not reference a certificate owned by this tenant"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "invalid_certificate_reference",
        title: "InvalidCertificateReference",
        detail: Exception.message(error),
        source_pointer: "/data/attributes/server_certificate_id",
        meta: %{server_certificate_id: error.server_certificate_id}
      }
    end
  end
end
