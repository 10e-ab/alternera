defmodule AlterneraProxy.SSL.Errors.TenantCaUnavailable do
  @moduledoc """
  Raised when a `AlterneraProxy.SSL.ServerCertificate` cannot be generated
  because the tenant's certificate authority is unusable: no active CA
  exists, its private key cannot be decrypted, or it has no remaining
  lifetime to sign against.

  Renders as JSON:API 422 `tenant_ca_unavailable`. Distinct from
  `InvalidPem`/`CertificateExpired`, which describe the *submitted* leaf —
  this one is about the *signing* CA, so the operator knows to provision or
  renew the tenant CA rather than to fix an upload.
  """
  use Splode.Error,
    fields: [:reason],
    class: :invalid

  def message(%{reason: :no_active_ca}) do
    "tenant has no active certificate authority — generate or activate one before issuing certificates"
  end

  def message(%{reason: :ca_expired}) do
    "the tenant certificate authority has expired — renew it before issuing certificates"
  end

  def message(%{reason: :decrypt_failed}) do
    "the tenant certificate authority's private key could not be decrypted"
  end

  def message(%{reason: :invalid_ca_pem}) do
    "the tenant certificate authority's stored certificate could not be parsed — re-provision the CA"
  end

  def message(%{reason: reason}) do
    "the tenant certificate authority is unavailable: #{inspect(reason)}"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "tenant_ca_unavailable",
        title: "TenantCaUnavailable",
        detail: Exception.message(error)
      }
    end
  end
end
