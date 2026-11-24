defmodule AlterneraProxyWeb.ResourcesLive.History do
  @moduledoc """
  A record's history on the Resources page (spec 069, T034).

  A resource's paper trail is kept as snapshots (`AlterneraProxy.Resource`:
  `change_tracking_mode :snapshot`, a version on destroy too), so every
  version holds the whole record. What a version changed is the difference
  between its snapshot and the one before it; the id, the tenant and
  timestamps are left out of that, as they are of **Compare**, which sets
  two snapshots side by side.

  `actor_labels/1` names the users the versions' `actor_id`s are, with one
  read of `AlterneraProxy.Accounts.User`; a version without an actor, or
  whose user is gone, was made by "system".
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxyWeb.ResourcesLive.Grid

  @ignored ~w(id tenant_id inserted_at updated_at)

  @typedoc "A version with what it changed: `%{field => %{from, to}}`."
  @type row :: %{version: struct(), changes: %{String.t() => %{from: term(), to: term()}}}

  @typedoc """
  For each reference field, `%{id => lookup key}`, so a version shows the
  referenced record's key as the grid does; an id it lacks (the target was
  deleted since) shows as the id.
  """
  @type refs :: %{String.t() => %{term() => term()}}

  @doc """
  The references `versions` hold, as `refs/0`: for each `belongs_to` field of
  `entry`, the keys of the records its values name, read through
  `Records.keys/3`.
  """
  @spec reference_labels(Registry.entry(), map(), [struct()]) :: refs()
  def reference_labels(entry, ctx, versions) do
    snapshots = Enum.map(versions, &snapshot/1)

    for field <- snapshots |> Enum.flat_map(&Map.keys/1) |> Enum.uniq(),
        {_rel, target} <- [Grid.reference(entry, field)],
        ids = snapshots |> Enum.map(&Map.get(&1, field)) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
        into: %{} do
      case Records.keys(target, ctx, ids) do
        {:ok, keys} -> {field, keys}
        {:error, _logged} -> {field, %{}}
      end
    end
  end

  @doc "`versions` (newest first) with what each changed since the one before it."
  @spec rows([struct()], refs()) :: [row()]
  def rows(versions, refs \\ %{}) do
    older = Enum.drop(versions, 1) ++ [nil]

    versions
    |> Enum.zip(older)
    |> Enum.map(fn {version, previous} ->
      %{version: version, changes: changes(snapshot(previous, refs), snapshot(version, refs))}
    end)
  end

  @doc "A version's snapshot, by attribute name, without the id, tenant and timestamps."
  @spec snapshot(struct() | nil, refs()) :: %{String.t() => term()}
  def snapshot(version, refs \\ %{})
  def snapshot(nil, _refs), do: %{}

  def snapshot(version, refs) do
    for {key, value} <- version.changes || %{},
        key = to_string(key),
        key not in @ignored,
        into: %{},
        do: {key, refs |> Map.get(key, %{}) |> Map.get(value, value)}
  end

  @doc "The fields that differ between two snapshots, as `%{field => %{from, to}}`."
  @spec changes(map(), map()) :: map()
  def changes(from, to) do
    for key <- Enum.uniq(Map.keys(from) ++ Map.keys(to)),
        Map.get(from, key) != Map.get(to, key),
        into: %{},
        do: {key, %{from: Map.get(from, key), to: Map.get(to, key)}}
  end

  @doc """
  Two versions side by side, older first: a row per field of either
  snapshot, `differs?` when the two values are not the same.
  """
  @spec compare(struct(), struct(), refs()) :: [
          %{field: String.t(), a: term(), b: term(), differs?: boolean()}
        ]
  def compare(a, b, refs \\ %{}) do
    {a, b} = ordered(a, b)
    {sa, sb} = {snapshot(a, refs), snapshot(b, refs)}

    for field <- Enum.sort(Enum.uniq(Map.keys(sa) ++ Map.keys(sb))) do
      %{
        field: field,
        a: Map.get(sa, field),
        b: Map.get(sb, field),
        differs?: Map.get(sa, field) != Map.get(sb, field)
      }
    end
  end

  @doc "The older and the newer of two versions."
  @spec ordered(struct(), struct()) :: {struct(), struct()}
  def ordered(a, b) do
    [older, newer] = Enum.sort_by([a, b], & &1.version_inserted_at, DateTime)
    {older, newer}
  end

  @doc "`%{actor_id => label}` for the versions' actors: the user's name and email, or the email."
  @spec actor_labels([struct()]) :: %{String.t() => String.t()}
  def actor_labels(versions) do
    case versions |> Enum.map(& &1.actor_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        User
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id, :email, :name])
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, users} ->
            Map.new(users, &{&1.id, user_label(&1)})

          {:error, error} ->
            Logger.error("Could not read the users of resource versions: #{inspect(error)}")
            %{}
        end
    end
  end

  defp user_label(%{name: name, email: email}) when is_binary(name) and name != "",
    do: "#{name} (#{email})"

  defp user_label(%{email: email}), do: to_string(email)

  @doc "Who made `version`, by `labels`."
  @spec actor(struct(), map()) :: String.t()
  def actor(%{actor_id: nil}, _labels), do: "system"
  def actor(%{actor_id: id}, labels), do: Map.get(labels, id, "system")

  @doc "What a version's action was, in words."
  @spec action(struct()) :: String.t()
  def action(%{version_action_type: :create}), do: "Created"
  def action(%{version_action_type: :update}), do: "Updated"
  def action(%{version_action_type: :destroy}), do: "Deleted"
  def action(%{version_action_type: type}), do: to_string(type)

  @doc "A snapshot value as text."
  @spec text(term()) :: String.t()
  def text(nil), do: "(not set)"
  def text(value), do: Grid.text(value)
end
