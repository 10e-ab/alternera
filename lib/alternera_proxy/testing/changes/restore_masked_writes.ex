defmodule AlterneraProxy.Testing.Changes.RestoreMaskedWrites do
  @moduledoc """
  Lets a caller who reads a `AlterneraProxy.Testing.Test` masked
  (`AlterneraProxy.MaskingAccess`) save it back without overwriting a hidden
  value with the mask token itself: an incoming mask token round-trips to
  the stored value, or the write is refused naming the field. A caller who
  reads unmasked may write any literal. See
  `AlterneraProxy.Testing.TestMasking.restore/4` for the exact rule.

  Attached to `:create` and `:update`, ahead of the storage-inference and
  matcher-refresh changes, so those see the restored (or refused) values.

  The stored values are the record's own. A caller inside the application
  may name another source in the changeset's context, under
  `:masked_write_source`: the web test editor does, for a test it built from
  a recorded exchange and showed masked before anything was stored. The
  context is set by the code that builds the changeset, never by the input
  of an API request.

  `changeset.context[:import_masked_source]` forces the restore even for a
  caller whose own scope is `:unmasked` — set by
  `AlterneraProxy.ExportImport.Importer` when the file being imported is
  itself marked masked (`AlterneraProxy.ExportImport.Exporter`), since that
  file's mask tokens do not mean "nothing was ever here" for anyone, not just
  for a caller who reads this tenant's data masked. See
  `AlterneraProxy.Testing.TestMasking.restore/5`.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Testing.TestMasking

  @impl true
  def change(changeset, _opts, context) do
    TestMasking.restore(
      changeset,
      resolve_tenant(changeset),
      context.actor,
      Map.get(changeset.context, :masked_write_source),
      force_masked: Map.get(changeset.context, :import_masked_source, false)
    )
  end

  # Mirrors AlterneraProxy.Testing.Test.hook_tenant/2: the changeset's tenant
  # (set from the JSON:API path param / multitenancy) is authoritative;
  # `tenant_id` accepted as an input attribute is the fallback for a caller
  # that supplies it directly (e.g. a bulk write that defers tenant scoping).
  defp resolve_tenant(changeset) do
    cond do
      is_binary(changeset.to_tenant) ->
        changeset.to_tenant

      is_binary(changeset.tenant) ->
        changeset.tenant

      is_binary(Ash.Changeset.get_attribute(changeset, :tenant_id)) ->
        Ash.Changeset.get_attribute(changeset, :tenant_id)

      true ->
        nil
    end
  end
end
