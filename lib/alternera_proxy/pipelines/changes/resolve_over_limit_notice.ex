defmodule AlterneraProxy.Pipelines.Changes.ResolveOverLimitNotice do
  @moduledoc """
  Clears a pipeline's "body over its limit" notification
  (`Pipelines.OverLimitNotices`) when an update leaves it no longer
  warning on the largest body the notification names: an `over_limit`
  other than `"warn"`, or a `body_max_bytes` that takes that body. Runs
  after the transaction commits, and only when the update changes either.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Pipelines.OverLimitNotices

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :body_max_bytes) or
         Ash.Changeset.changing_attribute?(changeset, :over_limit) do
      Ash.Changeset.after_transaction(changeset, fn
        _changeset, {:ok, record} = result ->
          OverLimitNotices.pipeline_saved(record)
          result

        _changeset, error ->
          error
      end)
    else
      changeset
    end
  end
end
