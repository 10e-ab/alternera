defmodule AlterneraProxyWeb.PipelinesLive.ReleaseContracts do
  @moduledoc """
  The schemas and API definitions two sides of a release comparison
  (`Workbench.ReleaseCompareItem`) serve, compared by revision.

  A release pins every schema (`pinned_schemas`, by name) and every API
  definition (`pinned_definitions`, by id) at the revision it was made with
  (`Changes.ApplyRelease`). Live serves the active release's pins under
  release control and what is stored otherwise (`SchemaRegistry.pinned/1`,
  `ApiDefinitions.pinned/1`); Saved and a selection of pipelines serve
  what is stored, as releasing them would pin it. A release made before
  pins existed pinned none: there is nothing to compare it by, so the
  comparison lists nothing and says which side it is (`unpinned`).

  Each schema or definition whose revision differs between the sides is
  one entry: added, changed or leaving, with both revisions. Its text diff
  is read on demand from the kept versions (`text/2`).

  The API versions the sides use, which a step with no version of its own
  reads, are compared apart (`api_versions/3`).
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.ApiVersions
  alias AlterneraProxy.Pipelines.PipelineRelease
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxyWeb.DiffHelper

  @type pins :: %{
          schemas: %{String.t() => pos_integer()},
          definitions: %{String.t() => pos_integer()}
        }

  @type entry :: %{
          kind: :schema | :api_definition,
          id: String.t(),
          key: String.t(),
          name: String.t(),
          status: :added | :changed | :removed,
          from_revision: pos_integer() | nil,
          to_revision: pos_integer() | nil
        }

  @doc """
  What the sides serve, compared: `%{entries: [entry], unpinned: %{from:
  boolean, to: boolean}}` (`unpinned`: a release that pinned none, and then
  no entries), or nil when either side's pins cannot be read (logged). `side` is
  `:live`, `:saved`, `{:selected, ids}` or a `PipelineRelease`.
  """
  @spec compare(String.t(), term(), term()) ::
          %{entries: [entry()], unpinned: %{from: boolean(), to: boolean()}} | nil
  def compare(tenant_id, from, to) do
    with {:ok, old} <- pins(tenant_id, from),
         {:ok, new} <- pins(tenant_id, to) do
      unpinned = %{from: old == :unpinned, to: new == :unpinned}

      if unpinned.from or unpinned.to do
        %{entries: [], unpinned: unpinned}
      else
        schemas = diff(:schema, old.schemas, new.schemas, fn _key, _revision -> nil end)

        definitions =
          diff(
            :api_definition,
            old.definitions,
            new.definitions,
            definition_names(tenant_id, old, new)
          )

        %{entries: definitions ++ schemas, unpinned: unpinned}
      end
    else
      :error -> nil
    end
  end

  @doc """
  The text diff of an entry (`DiffHelper.numbered_diff/2`), its old and new
  revision's source; an added or leaving one diffs against nothing.
  `:error` when either revision cannot be read (logged), rather than a diff
  against an empty text that would read as everything added or removed.
  """
  @spec text(String.t(), entry()) :: {:ok, [map()]} | :error
  def text(tenant_id, entry) do
    with {:ok, old} <- source(tenant_id, entry, entry.from_revision),
         {:ok, new} <- source(tenant_id, entry, entry.to_revision) do
      {:ok, DiffHelper.numbered_diff(old, new)}
    end
  end

  @type api_version_entry :: %{
          id: String.t(),
          name: String.t(),
          status: :added | :changed | :removed,
          from: String.t() | nil,
          to: String.t() | nil
        }

  @doc """
  The API versions the sides use (`ApiDefinitions.ApiVersions`), compared:
  `%{entries: [api_version_entry], unrecorded: %{from: boolean, to:
  boolean}}`, or nil when either side's cannot be read (logged). Live uses
  what live traffic reads (`ApiVersions.live/1`); Saved and a selection of
  pipelines the Active versions, which releasing them would record; a
  release what it recorded. A side that recorded none (a release made
  before versions were recorded, or live traffic under such a release) is
  `unrecorded`, and then there are no entries.
  """
  @spec api_versions(String.t(), term(), term()) ::
          %{entries: [api_version_entry()], unrecorded: %{from: boolean(), to: boolean()}}
          | nil
  def api_versions(tenant_id, from, to) do
    with {:ok, old} <- versions(tenant_id, from),
         {:ok, new} <- versions(tenant_id, to),
         {:ok, names} <- ApiVersions.names(tenant_id) do
      unrecorded = %{from: is_nil(old), to: is_nil(new)}

      entries =
        if unrecorded.from or unrecorded.to,
          do: [],
          else: version_entries(old, new, names)

      %{entries: entries, unrecorded: unrecorded}
    else
      # Logged by `ApiVersions`.
      :error -> nil
    end
  end

  defp versions(tenant_id, :live), do: ApiVersions.live(tenant_id)
  defp versions(_tenant_id, %PipelineRelease{api_versions: versions}), do: {:ok, versions}
  defp versions(tenant_id, _saved_or_selected), do: ApiVersions.active(tenant_id)

  defp version_entries(old, new, names) do
    old
    |> Map.keys()
    |> Enum.concat(Map.keys(new))
    |> Enum.uniq()
    |> Enum.flat_map(fn id ->
      case {old[id], new[id]} do
        {same, same} -> []
        {nil, to} -> [{id, :added, nil, to}]
        {from, nil} -> [{id, :removed, from, nil}]
        {from, to} -> [{id, :changed, from, to}]
      end
    end)
    |> Enum.map(fn {id, status, from, to} ->
      %{id: id, name: Map.get(names, id, id), status: status, from: from, to: to}
    end)
    |> Enum.sort_by(& &1.name)
  end

  # ---- Pins -----------------------------------------------------------------

  defp pins(tenant_id, :live) do
    with {:ok, schemas} <-
           live(SchemaRegistry.pinned(tenant_id), &SchemaRegistry.current_revisions/1, tenant_id),
         {:ok, definitions} <-
           live(ApiDefinitions.pinned(tenant_id), &ApiDefinitions.current_revisions/1, tenant_id) do
      {:ok, %{schemas: schemas, definitions: definitions}}
    end
  end

  defp pins(_tenant_id, %PipelineRelease{pinned_schemas: schemas, pinned_definitions: definitions})
       when is_map(schemas) and is_map(definitions),
       do: {:ok, %{schemas: schemas, definitions: definitions}}

  defp pins(_tenant_id, %PipelineRelease{}), do: {:ok, :unpinned}

  defp pins(tenant_id, _saved_or_selected), do: stored(tenant_id)

  defp stored(tenant_id) do
    with {:ok, schemas} <- ok(SchemaRegistry.current_revisions(tenant_id)),
         {:ok, definitions} <- ok(ApiDefinitions.current_revisions(tenant_id)) do
      {:ok, %{schemas: schemas, definitions: definitions}}
    end
  end

  # Without release control, or under a release that pinned none, live
  # traffic reads what is stored.
  defp live({:ok, %{} = pins}, _current, _tenant_id), do: {:ok, pins}
  defp live({:ok, nil}, current, tenant_id), do: ok(current.(tenant_id))
  # Logged by `pinned/1`.
  defp live(:error, _current, _tenant_id), do: :error

  # Logged by `current_revisions/1`.
  defp ok({:ok, pins}), do: {:ok, pins}
  defp ok({:error, _logged}), do: :error

  # ---- Entries --------------------------------------------------------------

  defp diff(kind, old, new, name_of) do
    old
    |> Map.keys()
    |> Enum.concat(Map.keys(new))
    |> Enum.uniq()
    |> Enum.flat_map(fn key ->
      case {old[key], new[key]} do
        {same, same} -> []
        {nil, to} -> [{key, :added, nil, to}]
        {from, nil} -> [{key, :removed, from, nil}]
        {from, to} -> [{key, :changed, from, to}]
      end
    end)
    |> Enum.map(fn {key, status, from, to} ->
      %{
        kind: kind,
        id: "#{kind}:#{key}",
        key: key,
        name: name_of.(key, from || to) || key,
        status: status,
        from_revision: from,
        to_revision: to
      }
    end)
    |> Enum.sort_by(& &1.name)
  end

  # A definition is pinned by id; its name is the one it had at the
  # revision a side holds, read from its kept versions (it may be gone), in
  # one query for every definition that differs. One whose name cannot be
  # read shows its id.
  defp definition_names(tenant_id, old, new) do
    wanted =
      for {id, revision} <- Enum.concat(old.definitions, new.definitions),
          Map.get(old.definitions, id) != Map.get(new.definitions, id),
          uniq: true,
          do: {id, revision}

    names =
      case ApiDefinitions.revision_names(tenant_id, wanted) do
        {:ok, names} -> names
        # Logged by `revision_names/2`.
        :error -> %{}
      end

    fn id, revision -> Map.get(names, {id, revision}) end
  end

  defp source(_tenant_id, _entry, nil), do: {:ok, ""}

  defp source(tenant_id, %{kind: :schema, key: name}, revision) do
    case SchemaRegistry.revision_source(tenant_id, name, revision) do
      {:ok, source} when is_binary(source) ->
        {:ok, source}

      _no_source ->
        case SchemaRegistry.revision_body(tenant_id, name, revision) do
          {:ok, body} -> {:ok, Jason.encode!(body, pretty: true)}
          # Logged by `revision_body/3`.
          :error -> :error
        end
    end
  end

  defp source(tenant_id, %{kind: :api_definition, key: id}, revision) do
    case ApiDefinitions.revision_snapshot(tenant_id, id, revision) do
      {:ok, %{"source" => source}} when is_binary(source) -> {:ok, source}
      {:ok, %{"document" => %{} = document}} -> {:ok, Jason.encode!(document, pretty: true)}
      # Logged by `revision_snapshot/3`.
      _unreadable -> :error
    end
  end
end
