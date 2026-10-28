defmodule AlterneraProxy.Proxy.ReverseSite.Changes.EnforceCertificateReference do
  @moduledoc """
  When `server_certificate_id` is set, verifies it resolves to a
  `AlterneraProxy.SSL.ServerCertificate` owned by the SAME tenant, adding a
  `ReverseSite.Errors.InvalidCertificateReference` (422) otherwise.

  `AlterneraProxy.SSL.ServerCertificate` is referenced only by module atom,
  at runtime, inside this function body — never via a compile-time `Ash`
  relationship/DSL entry — so this file has no compile-order dependency on
  that (concurrently developed) resource.

  Registered as a `before_action` hook (not a plain synchronous change) so
  it runs after tenant resolution: the changeset's `tenant` is only
  guaranteed correct once `Ash.Actions.*.run/4` threads the `tenant:` option
  through (some call sites — e.g. `for_create(:create, attrs) |>
  Ash.create!(tenant: t)` — pass the tenant to the second call, not to
  `for_create`, so it is NOT yet set while the changeset is first built).
  `before_action` hooks run inside the same transaction as the write, after
  authorization, with the tenant already resolved either way.
  """
  use Ash.Resource.Change

  alias AlterneraProxy.Proxy.ReverseSite.Errors.InvalidCertificateReference

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &check/1)
  end

  defp check(changeset) do
    case Ash.Changeset.get_attribute(changeset, :server_certificate_id) do
      nil ->
        changeset

      cert_id ->
        tenant_id = changeset.tenant || Ash.Changeset.get_attribute(changeset, :tenant_id)

        case Ash.get(AlterneraProxy.SSL.ServerCertificate, cert_id,
               tenant: tenant_id,
               authorize?: false
             ) do
          {:ok, _certificate} ->
            changeset

          {:error, reason} ->
            # Fires for a genuinely missing certificate, a cross-tenant
            # reference (the get is tenant-scoped), or a transient lookup error
            # — indistinguishable to the caller, so log the real reason.
            Logger.warning(
              "[EnforceCertificateReference] certificate #{inspect(cert_id)} not " <>
                "resolvable for tenant #{inspect(tenant_id)}: #{inspect(reason)}"
            )

            Ash.Changeset.add_error(
              changeset,
              InvalidCertificateReference.exception(server_certificate_id: cert_id)
            )
        end
    end
  end
end
