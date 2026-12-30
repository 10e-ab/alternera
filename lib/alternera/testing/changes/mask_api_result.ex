defmodule Alternera.Testing.Changes.MaskApiResult do
  @moduledoc """
  Masks the `Alternera.Testing.Test` a JSON:API write answers with, per
  `Alternera.MaskingAccess`, as `Testing.Preparations.MaskApiResults`
  masks what the API reads.

  ash_json_api serialises the record a create, an update or a destroy
  returns, and no masked read runs on that path: a key that reads masked
  got a test's stored values by changing its description, and a recorded
  exchange's by making a test from it.

  Only a request of the JSON:API is masked. The web editor, the importer
  and the MCP tools call the same actions and need the stored record (they
  mask what they show themselves). `AlterneraWeb.AshJsonApiRouter` marks
  its requests with `context/0` in the action's context; the mark never
  comes from the request.

  The hook is an `after_transaction` one and the action's last change, so
  the version record, the cache refreshes, the broadcast and the release of
  body files before it all read the stored values. It changes the returned
  record only, never the row.
  """
  use Ash.Resource.Change

  alias Alternera.MaskingAccess
  alias Alternera.Testing.TestMasking

  @doc "What marks an action as called by the JSON:API."
  @spec context() :: %{json_api?: true}
  def context, do: %{json_api?: true}

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_transaction(changeset, fn
      %{context: %{json_api?: true}} = changeset, {:ok, record} ->
        tenant_id = changeset.tenant || record.tenant_id
        {:ok, TestMasking.mask(record, MaskingAccess.scope(context.actor, tenant_id))}

      _changeset, result ->
        result
    end)
  end
end
