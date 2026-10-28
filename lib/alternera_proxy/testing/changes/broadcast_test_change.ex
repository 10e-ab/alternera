defmodule AlterneraProxy.Testing.Changes.BroadcastTestChange do
  @moduledoc """
  Tells the tenant's open editors and Tests lists that a test was written.
  After the transaction commits (a subscriber must not act on a change that
  is not yet durable) it broadcasts on `AlterneraProxy.PubSub`, topic
  `"tests:<tenant_id>"`:

    * `{:test_changed, tenant_id, test_id, meta}` after a create or update
    * `{:tests_deleted, tenant_id, [test_id], meta}` after a destroy

  `meta` is a `AlterneraProxy.Changes.Meta`: what happened, the test's name,
  who wrote it and through what, and the `:change_origin` the writer put in
  the changeset context (spec 061).

  This is not the `"tenant:<id>:tests"` topic, which carries run progress.
  The tenant comes from the changeset (a bulk caller's narrow select leaves
  `record.tenant_id` unloaded), the record is the fallback. A failed
  broadcast is logged and never fails the write, which has already committed.
  """
  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Changes.Meta

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} = result ->
        broadcast(changeset, record, context)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end

  defp broadcast(changeset, record, context) do
    case tenant_id(changeset, record) do
      nil ->
        :ok

      tenant_id ->
        meta = Meta.from_changeset(changeset, record, actor: context.actor)

        message =
          case changeset.action.type do
            :destroy -> {:tests_deleted, tenant_id, [record.id], meta}
            _ -> {:test_changed, tenant_id, record.id, meta}
          end

        case Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, "tests:#{tenant_id}", message) do
          :ok ->
            :ok

          {:error, error} ->
            Logger.error("Failed to broadcast a change of test #{record.id}: #{inspect(error)}")
        end
    end
  end

  defp tenant_id(changeset, record) do
    cond do
      is_binary(changeset.to_tenant) -> changeset.to_tenant
      is_binary(changeset.tenant) -> changeset.tenant
      is_binary(record.tenant_id) -> record.tenant_id
      true -> nil
    end
  end
end
