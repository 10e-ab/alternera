defmodule AlterneraProxy.SSL.Changes.TombstoneProxyClientCertificate do
  @moduledoc """
  Records a `AlterneraProxy.SSL.ProxyClientCertificateTombstone` for the
  certificate a `:destroy` removes, inside the destroy's transaction.

  A change rather than a notifier (contrast `Notifiers.ReleaseTenantCertificate`):
  that notifier exists because its actions are atomic and a hooked change would
  be skipped. `ProxyClientCertificate.:destroy` already sets
  `require_atomic? false`, so a change's hooks run for every caller, and
  `after_action` keeps the tombstone atomic with the delete: either both
  commit, or the certificate stays and no tombstone is left behind. A failing
  tombstone write fails the destroy, which is the safe direction (the
  certificate remains registered and the operator is told).
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.SSL.ProxyClientCertificateTombstone
  alias AlterneraProxy.SystemActor

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, certificate ->
      attrs = %{
        fingerprint_sha256: certificate.fingerprint_sha256,
        tenant_id: certificate.tenant_id
      }

      case ProxyClientCertificateTombstone
           |> Ash.Changeset.for_create(:record, attrs, actor: SystemActor.new())
           |> Ash.create() do
        {:ok, _tombstone} ->
          {:ok, certificate}

        {:error, error} ->
          Logger.error(
            "[ProxyClientCertificate] could not record tombstone for certificate " <>
              "#{certificate.id} of tenant #{certificate.tenant_id}: #{inspect(error)}"
          )

          {:error, error}
      end
    end)
  end
end
