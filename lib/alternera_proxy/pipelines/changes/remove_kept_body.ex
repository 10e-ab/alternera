defmodule AlterneraProxy.Pipelines.Changes.RemoveKeptBody do
  @moduledoc """
  Removes a deleted pipeline's kept upstream response body
  (`Pipelines.PreviewUpstream.body_file/2`): the file a "Call upstream now"
  over 64 KB left in the tenant's body storage, which nothing else would
  reach once the pipeline row is gone.

  Runs after the transaction commits, so a delete that rolls back keeps
  the file its entry still names.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Pipelines.PreviewUpstream

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, record} = result ->
        PreviewUpstream.forget_body(record.tenant_id, record.id)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end
end
