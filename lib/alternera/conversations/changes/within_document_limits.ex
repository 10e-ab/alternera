defmodule Alternera.Conversations.Changes.WithinDocumentLimits do
  @moduledoc """
  Refuses an uploaded file the tenant has no room for: over its limit on
  documents (`StorageLimits.max_bytes(tenant_id, :documents)`), or on a
  request, a system or a person that has as many files as one may have
  (`StorageLimits.documents_per_subject/0`).

  It is on every action that writes a file's bytes, an import's included, and
  counts in the write's transaction under a lock of the tenant's, so that
  uploads made at once cannot each see the room of the others. A page or a
  generated document has no bytes and is not counted.
  """

  use Ash.Resource.Change

  import Ecto.Query, only: [from: 2, where: 3]

  alias Alternera.Conversations.Document
  alias Alternera.Repo
  alias Alternera.StorageLimits

  @subjects [:intake_id, :system_id, :person_id]

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :data),
      do: Ash.Changeset.before_action(changeset, &check/1),
      else: changeset
  end

  defp check(changeset) do
    case Ash.Changeset.get_attribute(changeset, :data) do
      data when is_binary(data) -> check(changeset, byte_size(data))
      _none -> changeset
    end
  end

  defp check(changeset, bytes) do
    tenant_id = changeset.tenant || Ash.Changeset.get_attribute(changeset, :tenant_id)
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["documents:" <> tenant_id])

    limit = StorageLimits.max_bytes(tenant_id, :documents)
    most = StorageLimits.documents_per_subject()

    cond do
      limit > 0 and used(tenant_id, changeset.data.id) + bytes > limit ->
        refuse(
          changeset,
          "does not fit: the tenant's documents may take #{StorageLimits.said(limit)} in all. " <>
            "Delete documents, or ask whoever runs the installation for more"
        )

      # An import's update changes a file that is there already.
      most > 0 and changeset.action_type == :create and on_subject(tenant_id, changeset) >= most ->
        refuse(
          changeset,
          "is one too many: there are #{most} files here already. Delete some first"
        )

      true ->
        changeset
    end
  end

  defp refuse(changeset, message),
    do: Ash.Changeset.add_error(changeset, field: :data, message: message)

  @doc "The bytes of the tenant's uploaded documents."
  @spec used(String.t(), String.t() | nil) :: non_neg_integer()
  def used(tenant_id, except_id \\ nil) do
    query =
      from(d in Document,
        where: d.tenant_id == ^tenant_id and d.kind == :file,
        select: type(coalesce(sum(d.size), 0), :integer)
      )

    query = if except_id, do: where(query, [d], d.id != ^except_id), else: query
    Repo.one(query)
  end

  defp on_subject(tenant_id, changeset) do
    {field, id} =
      Enum.find_value(@subjects, fn field ->
        id = Ash.Changeset.get_attribute(changeset, field)
        id && {field, id}
      end)

    Repo.aggregate(
      from(d in Document,
        where: d.tenant_id == ^tenant_id and d.kind == :file and field(d, ^field) == ^id
      ),
      :count
    )
  end
end
