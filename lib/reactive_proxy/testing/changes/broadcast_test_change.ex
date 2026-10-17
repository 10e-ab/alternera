defmodule ReactiveProxy.Testing.Changes.BroadcastTestChange do
  @moduledoc """
  Tells the tenant's open editors that a test was written. After the
  transaction commits (a subscriber must not act on a change that is not yet
  durable) it broadcasts on `ReactiveProxy.PubSub`, topic `"tests:<tenant_id>"`:

    * `{:test_changed, tenant_id, test_id}` after a create or update
    * `{:tests_deleted, tenant_id, [test_id]}` after a destroy

  This is not the `"tenant:<id>:tests"` topic, which carries run progress.
  The tenant comes from the changeset (a bulk caller's narrow select leaves
  `record.tenant_id` unloaded), the record is the fallback.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} = result ->
        broadcast(changeset, record)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end

  defp broadcast(changeset, record) do
    case tenant_id(changeset, record) do
      nil ->
        :ok

      tenant_id ->
        message =
          case changeset.action.type do
            :destroy -> {:tests_deleted, tenant_id, [record.id]}
            _ -> {:test_changed, tenant_id, record.id}
          end

        Phoenix.PubSub.broadcast(ReactiveProxy.PubSub, "tests:#{tenant_id}", message)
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
