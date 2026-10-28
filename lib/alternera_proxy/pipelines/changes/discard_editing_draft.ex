defmodule AlterneraProxy.Pipelines.Changes.DiscardEditingDraft do
  @moduledoc """
  Once a document is destroyed, its live-editing draft
  (`Editing.Draft`, document id the record's id) goes with it. The draft's
  kind is the `kind` option, `:pipeline` by default (`change
  {DiscardEditingDraft, kind: :test}` for a test). A document without a
  draft is the usual case; a failure to remove one is logged and does not
  fail the destroy.
  """
  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Editing.Draft
  alias AlterneraProxy.SystemActor

  @impl true
  def change(changeset, opts, _context) do
    kind = Keyword.get(opts, :kind, :pipeline)

    Ash.Changeset.after_action(changeset, fn changeset, record ->
      discard(kind, changeset, record)
      {:ok, record}
    end)
  end

  defp discard(kind, changeset, record) do
    opts = [actor: SystemActor.new(), tenant: tenant_id(changeset, record)]
    document_id = to_string(record.id)

    case Draft
         |> Ash.Query.for_read(:by_key, %{kind: kind, document_id: document_id}, opts)
         |> Ash.read_one() do
      {:ok, nil} ->
        :ok

      {:ok, draft} ->
        case Ash.destroy(draft, opts) do
          :ok ->
            :ok

          {:error, error} ->
            Logger.error(
              "Could not delete the editing draft of #{kind} #{document_id}: #{inspect(error)}"
            )
        end

      {:error, error} ->
        Logger.error(
          "Could not read the editing draft of #{kind} #{document_id}: #{inspect(error)}"
        )
    end
  end

  defp tenant_id(changeset, record) do
    cond do
      is_binary(changeset.to_tenant) -> changeset.to_tenant
      is_binary(changeset.tenant) -> changeset.tenant
      true -> record.tenant_id
    end
  end
end
