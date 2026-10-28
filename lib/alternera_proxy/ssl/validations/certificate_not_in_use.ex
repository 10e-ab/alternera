defmodule AlterneraProxy.SSL.Validations.CertificateNotInUse do
  @moduledoc """
  Refuses to destroy a `AlterneraProxy.SSL.ServerCertificate` while it is
  referenced by any `AlterneraProxy.Proxy.ReverseSite`
  (specs/026-reverse-proxy-support/data-model.md §3: "Destroy validation:
  refused while referenced by any site").

  Defensive by design: `ReverseSite` (feature 026 T015) is being
  implemented concurrently and may not be a compiled Ash resource yet in
  any given build. This module references it only by module name (never
  in a `relationships do` block, which would force a compile-time
  dependency), and treats a not-yet-loaded/not-yet-an-Ash-resource module
  as "no sites reference this certificate" rather than failing to compile
  or raising at runtime. Once `ReverseSite` lands, this check activates
  automatically — no further change needed here.
  """
  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias AlterneraProxy.SSL.Errors.CertificateInUse
  alias Ash.Resource.Info

  @reverse_site_module AlterneraProxy.Proxy.ReverseSite

  @impl true
  def validate(changeset, _opts, _context) do
    if in_use?(changeset) do
      {:error, CertificateInUse.exception([])}
    else
      :ok
    end
  end

  defp in_use?(changeset) do
    if Info.resource?(@reverse_site_module) do
      cert_id = changeset.data.id
      tenant_id = changeset.data.tenant_id

      @reverse_site_module
      |> Ash.Query.filter(server_certificate_id == ^cert_id)
      |> Ash.exists?(authorize?: false, tenant: tenant_id)
    else
      false
    end
  rescue
    error ->
      # The not-yet-compiled case is handled above via Info.resource?; anything
      # reaching here (DB timeout, connection error, unexpected query failure)
      # is a genuine failure. Fail CLOSED — treating it as "not in use" would
      # let the destroy delete a certificate that may still be serving live TLS.
      Logger.error(
        "[CertificateNotInUse] in-use check failed for certificate " <>
          "#{inspect(changeset.data.id)}; refusing destroy (fail-closed): #{inspect(error)}"
      )

      true
  end
end
