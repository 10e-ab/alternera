defmodule Alternera.Testing.Preparations.MaskVersionChanges do
  @moduledoc """
  Masks the `changes` of a test's version records (`Testing.Test.Version`)
  loaded by a JSON:API read, under the actor's `MaskingAccess.scope/2`,
  as the web application's version history and the MCP version tools show
  them (`Testing.TestDisplayMasking.version_changes/2`). A test stores the
  recorded values it was made from, and its versions hold them too.

  `Test` names it as the `:prepare` option of `PaperTrail.VersionJsonApi`,
  which attaches it only to the API read actions it adds (`:api_read`,
  `:api_get`), never to `:read`, which the version history and the MCP
  tools read and mask themselves.
  """

  use Ash.Resource.Preparation

  alias Alternera.MaskingAccess
  alias Alternera.Testing.TestMasking

  @impl true
  def prepare(query, _opts, context) do
    tenant_id = context.tenant || query.tenant || query.to_tenant

    Ash.Query.after_action(query, fn _query, records ->
      scope = MaskingAccess.scope(context.actor, tenant_id)

      {:ok,
       Enum.map(records, fn record ->
         %{record | changes: mask(record.changes, scope)}
       end)}
    end)
  end

  # What `Testing.TestDisplayMasking.version_changes/2` does, through
  # `TestMasking` alone: `Test` names this module at compile time, and
  # `TestDisplayMasking` leads back to `Test`, a compile-connected cycle.
  defp mask(%{} = changes, scope), do: TestMasking.mask_changes(changes, scope)
  defp mask(changes, _scope), do: changes
end
