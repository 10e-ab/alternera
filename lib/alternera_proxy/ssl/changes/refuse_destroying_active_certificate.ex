defmodule AlterneraProxy.SSL.Changes.RefuseDestroyingActiveCertificate do
  @moduledoc """
  Refuses to destroy the certificate a tenant is currently signing with.

  Deleting a tenant's active CA drops every HTTPS connection to a blind
  passthrough tunnel with nothing said about it, while deactivating the same
  row at least raises the "no active CA" warning
  (`AlterneraProxy.SSL.CaNotifications`). The certificates tab has always
  hidden Delete on the active row; this is what tells the MCP tool and the
  JSON:API route the same thing.

  ## Why a locked re-read and not `changeset.data.active`

  The flag on the changeset's record is whatever the caller's own `Ash.get`
  loaded, which is both too old and too new to decide this: a caller holding a
  struct from before a deactivation would be refused a delete that is now
  legitimate, and — the case that matters — an activation landing between the
  caller's read and this transaction would let the delete through and take the
  tenant's live CA with it, defeating the guard.

  So the check re-reads the row inside the destroy's own transaction with
  `FOR UPDATE`. `:activate` updates this row (and takes the tenant's
  activation advisory lock, see `SSL.CertificateActivationLock`), so the two
  serialise: an activation either commits before this read, which then sees
  `active: true` and refuses, or waits behind it and finds the row gone.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Ash.Error.Changes.InvalidChanges

  @message "deactivate the certificate before deleting it"

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &refuse_if_active/1)
  end

  defp refuse_if_active(changeset) do
    tenant_id = changeset.tenant || changeset.data.tenant_id

    case locked_row(changeset.data.id, tenant_id) do
      {:ok, %{active: true}} ->
        # An error, never a raise: this has to come back to the caller as a
        # refusal it can render, not as an exception out of `Ash.destroy/2`.
        Ash.Changeset.add_error(changeset, InvalidChanges.exception(message: @message))

      {:ok, _inactive_or_missing} ->
        changeset

      {:error, error} ->
        Logger.error(
          "[RefuseDestroyingActiveCertificate] could not re-read certificate " <>
            "#{changeset.data.id} for tenant #{tenant_id}: #{inspect(error)}"
        )

        # Refuse rather than guess. The row is the only thing that knows
        # whether this is the tenant's signing CA, and deleting it wrongly is
        # the failure this change exists to prevent.
        Ash.Changeset.add_error(
          changeset,
          InvalidChanges.exception(
            message: "could not check whether this certificate is active; nothing was deleted"
          )
        )
    end
  end

  defp locked_row(id, tenant_id) do
    AlterneraProxy.SSL.TenantCertificate
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.lock("FOR UPDATE")
    |> Ash.read_one(actor: AlterneraProxy.SystemActor.new(), authorize?: false)
  end
end
