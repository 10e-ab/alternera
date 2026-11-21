defmodule AlterneraProxy.Pipelines.ApiExamples.LandLast do
  @moduledoc """
  A new `Pipelines.ApiExample` lands last among its operation's: its
  `position` is one past the highest there is, 0 for the first.

  The highest is read in the create's transaction, under an advisory
  transaction lock on the definition's operation, so two examples made at
  the same moment take two positions: the second waits for the first's
  commit and reads its row. The lock is this module's own:
  `ApiExamples.reorder/5` locks the operation's rows instead and never
  takes this one, and a create locks no example row, so neither waits for
  the other in a circle. Outside a transaction the lock is released as
  soon as it is taken and the read is as good as unlocked: two examples
  may then take the same position, and the key orders them until a move
  numbers the operation's examples again.

  A caller that makes many examples in one transaction places them itself,
  with `example_position` in the context (`ApiExamples.next_positions/1`,
  the importers): no lock is taken and nothing is read. A position the
  caller forces (`Ash.Changeset.force_change_attribute/3`) is kept too.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias AlterneraProxy.Repo
  alias Ecto.Adapters.SQL

  @impl true
  def change(changeset, _opts, _context), do: Ash.Changeset.before_action(changeset, &place/1)

  # The attribute's default (0) is a change like any other; `defaults`
  # names the ones nothing else set.
  defp place(changeset) do
    case {:position in changeset.defaults, changeset.context} do
      {false, _context} ->
        changeset

      {true, %{example_position: position}} when is_integer(position) and position >= 0 ->
        Ash.Changeset.force_change_attribute(changeset, :position, position)

      {true, _context} ->
        place_last(changeset)
    end
  end

  defp place_last(changeset) do
    definition_id = Ash.Changeset.get_attribute(changeset, :api_definition_id)
    operation = Ash.Changeset.get_attribute(changeset, :operation)
    tenant_id = changeset.tenant || Ash.Changeset.get_attribute(changeset, :tenant_id)

    with :ok <- lock(definition_id, operation),
         {:ok, highest} <-
           changeset.resource
           |> Ash.Query.filter(api_definition_id == ^definition_id and operation == ^operation)
           |> Ash.max(:position, authorize?: false, tenant: tenant_id) do
      position = if highest, do: highest + 1, else: 0
      Ash.Changeset.force_change_attribute(changeset, :position, position)
    else
      {:error, error} ->
        Logger.error(
          "Failed to read the positions of the examples of #{operation} of API definition " <>
            "#{definition_id} for a new one: #{inspect(error)}"
        )

        Ash.Changeset.add_error(changeset, error)
    end
  end

  # Held to the end of the transaction the create runs in.
  defp lock(definition_id, operation) do
    case SQL.query(Repo, "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
           "api_example_position:#{definition_id}:#{operation}"
         ]) do
      {:ok, _result} -> :ok
      {:error, error} -> {:error, error}
    end
  end
end
