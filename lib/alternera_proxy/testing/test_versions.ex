defmodule AlterneraProxy.Testing.TestVersions do
  @moduledoc """
  A test's versions as whole tests, for the test editor's History
  (`TestsLive.Editor.History`). A version record of a test holds only what
  its save changed (`change_tracking_mode(:changes_only)`), so the test as
  it stood at a version is every record up to it laid over the one before.
  Attributes the versions ignore (the bookkeeping) are not part of it.

  Each version is numbered from 1, oldest first; `revision` is that number,
  as a pipeline's revision names its versions in `Components.VersionList`.
  """

  require Ash.Query

  alias AlterneraProxy.Editing.TestDocument
  alias AlterneraProxy.Testing.Test
  alias Ash.Resource.Info

  @binary_fields ~w(request_binary_body response_binary_body)
  # Not the test's to restore: `:update` takes neither, or they say which
  # test this is.
  @not_restored ~w(id tenant_id type)a

  @type version :: %{
          id: String.t(),
          revision: pos_integer(),
          action: atom(),
          at: DateTime.t(),
          fields: [String.t()],
          state: map()
        }

  @doc """
  The test's versions, newest first, each with the test as it stood then
  (`state`, string keys). Read without an actor, as `Components.VersionHistory`
  does: the caller has the test open.
  """
  @spec read(String.t(), String.t()) :: {:ok, [version()]} | {:error, term()}
  def read(test_id, tenant_id) do
    Test.Version
    |> Ash.Query.filter(version_source_id == ^test_id)
    |> Ash.Query.sort(version_inserted_at: :asc)
    |> Ash.read(authorize?: false, tenant: tenant_id)
    |> case do
      {:ok, records} -> {:ok, records |> Enum.with_index(1) |> states() |> Enum.reverse()}
      {:error, error} -> {:error, error}
    end
  end

  defp states(indexed) do
    {versions, _state} =
      Enum.map_reduce(indexed, %{}, fn {record, revision}, state ->
        changes = record.changes || %{}
        state = Map.merge(state, changes)

        {%{
           id: record.id,
           revision: revision,
           action: record.version_action_type,
           at: record.version_inserted_at,
           fields: changes |> Map.keys() |> List.delete("tenant_id") |> Enum.sort(),
           state: state
         }, state}
      end)

    versions
  end

  @doc "The test document a version's `state` makes."
  @spec document(map()) :: TestDocument.t()
  def document(state) do
    state
    |> Map.new(fn
      {field, value} when field in @binary_fields and is_binary(value) ->
        {field, decoded(value)}

      pair ->
        pair
    end)
    |> TestDocument.from_stored()
  end

  # A version record holds a binary as Base64.
  defp decoded(value) do
    case Base.decode64(value) do
      {:ok, bytes} -> bytes
      :error -> value
    end
  end

  @doc "The fields that differ between two versions' states, sorted."
  @spec changed_fields(map(), map()) :: [String.t()]
  def changed_fields(older, newer) do
    (Map.keys(older) ++ Map.keys(newer))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(older, &1) != Map.get(newer, &1)))
    |> Enum.sort()
  end

  @doc """
  Saves a version's whole state as `test`, as `actor`: a save of its own, so
  it becomes the newest version and nothing is lost.
  """
  @spec restore(struct(), map(), term(), String.t()) :: {:ok, struct()} | {:error, term()}
  def restore(test, state, actor, tenant_id) do
    accepted = Info.action(Test, :update).accept -- @not_restored
    params = state |> document() |> TestDocument.to_stored() |> Map.take(accepted)

    # The page restoring it is the change's origin (`Changes.Meta`), so a
    # live Tests list does not mark its own restore as someone else's change.
    test
    |> Ash.Changeset.for_update(:update, params,
      actor: actor,
      tenant: tenant_id,
      context: %{change_origin: self()}
    )
    |> Ash.update(actor: actor, tenant: tenant_id)
  end
end
