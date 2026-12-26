defmodule Alternera.Intakes.Changes.RefuseBuiltWithDraft do
  @moduledoc """
  Refuses to mark a request as built while it holds a draft of a pipeline
  (`Intakes.Drafts`). Nothing puts a draft into its pipeline yet, so the
  request would say it is built while its changes and their tests are
  still only in the draft. The draft is discarded first, once its changes
  are saved in the pipeline. The request is locked before its drafts are
  read, so that none is being taken meanwhile (`RequestOpen`).
  """

  use Ash.Resource.Change

  alias Alternera.Intakes.Changes.RequestOpen
  alias Alternera.Intakes.Drafts

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.get_argument(changeset, :to) == :built,
      do: Ash.Changeset.before_action(changeset, &refuse/1),
      else: changeset
  end

  defp refuse(changeset) do
    %{id: id, tenant_id: tenant_id} = changeset.data

    held =
      with {:ok, _status} <- RequestOpen.lock(id, tenant_id), do: Drafts.held(id, tenant_id)

    case held do
      {:ok, []} ->
        changeset

      {:ok, names} ->
        Ash.Changeset.add_error(changeset,
          field: :to,
          message:
            "the request still has a draft of #{Enum.join(names, " and ")}: save its changes in " <>
              "the pipeline and discard the draft first"
        )

      {:error, _logged} ->
        Ash.Changeset.add_error(changeset,
          field: :to,
          message: "the request's drafts could not be read, so it was not marked as built"
        )
    end
  end
end
