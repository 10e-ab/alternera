defmodule Alternera.Changes.InTenant do
  @moduledoc """
  A validation: the ids a record names belong to its own tenant. A foreign
  key checks only that the row is somewhere, so whoever knew an id could hang
  a record on another tenant's row, and have it read or marked changed from
  here.

  Options:

    * `ids`: `[{attribute, table}]`, the attribute holding an id, or a list
      of them, of a row of `table`, which has a `tenant_id`.
    * `members`: `[attribute]`, each the id of a user: a member or a guest
      of the tenant, or a super admin, who works in any (`user?/2`).

  Only what the write adds is checked: a row gone since then does not stop a
  later edit of the record. Read with SQL, not through the resources: some
  are in boundaries the callers may not use, and what the actor may read is
  not the question. An import checks its own references and does not use it.
  """
  use Ash.Resource.Validation

  require Logger

  alias Alternera.Repo

  @impl true
  def validate(changeset, opts, _context) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant

    rows = for {key, table} <- opts[:ids] || [], do: {key, "SELECT id FROM #{table} WHERE "}
    members = for key <- opts[:members] || [], do: {key, :member}

    Enum.find_value(rows ++ members, :ok, fn {key, source} ->
      case check(added(changeset, key), source, tenant_id) do
        :ok -> nil
        {:error, message} -> {:error, field: key, message: message}
      end
    end)
  end

  @doc """
  Whether a user may be named on a record of the tenant: for code that gives
  a record to someone who may have left since. False when it cannot be read.
  """
  @spec user?(String.t() | nil, String.t()) :: boolean()
  def user?(nil, _tenant_id), do: false
  def user?(user_id, tenant_id), do: check([user_id], :member, tenant_id) == :ok

  defp added(changeset, key) do
    if Ash.Changeset.changing_attribute?(changeset, key) do
      before = changeset.data |> Map.get(key) |> List.wrap()

      changeset
      |> Ash.Changeset.get_attribute(key)
      |> List.wrap()
      |> Enum.uniq()
      |> Kernel.--(before)
    else
      []
    end
  end

  defp check([], _source, _tenant_id), do: :ok

  defp check(ids, source, tenant_id) do
    params = [Enum.map(ids, &Ecto.UUID.dump!/1), Ecto.UUID.dump!(to_string(tenant_id))]

    case Repo.query(sql(source), params) do
      {:ok, %{num_rows: found}} when found == length(ids) ->
        :ok

      {:ok, _fewer} ->
        {:error, "is not of this tenant"}

      {:error, error} ->
        Logger.error("Whether #{inspect(ids)} are of tenant #{tenant_id}: #{inspect(error)}")
        {:error, "could not be checked"}
    end
  end

  defp sql(:member) do
    """
    SELECT id FROM users WHERE id = ANY($1) AND (is_super_admin OR EXISTS (
      SELECT 1 FROM user_tenant_memberships m
      WHERE m.user_id = users.id AND m.tenant_id = $2))
    """
  end

  defp sql(select), do: select <> "id = ANY($1) AND tenant_id = $2"
end
