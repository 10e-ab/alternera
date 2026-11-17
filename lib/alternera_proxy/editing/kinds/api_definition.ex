defmodule AlterneraProxy.Editing.Kinds.ApiDefinition do
  @moduledoc """
  API definitions in an editing session (`Editing.Kind`):
  `ApiDefinitions.DraftDocument`, a change per field and label (`draft_diff/3`),
  and `{:api_definition_changed, _, id, _}` / `{:api_definitions_deleted, _,
  ids, _}` on `ApiDefinitions.change_topic/1`, of which only the session's
  own definition is news.

  The live check reads the YAML text (`YamlSource.read/1`): a text that
  does not read is marked on `"source"`; the resource's own checks (OpenAPI
  3.1, the schemas it refers to, the namespace) run at Save. A save writes
  only the fields the draft changes against the stored definition it
  started from, with `expected_updated_at`, so one saved elsewhere since is
  refused (`stale?/1`, `LockedSave`'s refusal) and the draft is marked
  diverged.
  """

  @behaviour AlterneraProxy.Editing.Kind

  alias AlterneraProxy.Editing.DraftDiff
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.DraftDocument
  alias AlterneraProxy.Pipelines.YamlSource

  @impl true
  def resource, do: AlterneraProxy.Pipelines.ApiDefinition

  @impl true
  def version_resource, do: AlterneraProxy.Pipelines.ApiDefinition.Version

  @impl true
  def document, do: DraftDocument

  @impl true
  def draft_diff(base, draft, log) do
    log = DraftDiff.since_rebase(log)

    fields =
      for field <- DraftDocument.fields(), base[field] != draft[field] do
        item("meta", field, base[field], draft[field])
      end

    from = base["labels"] || %{}
    to = draft["labels"] || %{}

    labels =
      for key <- Enum.sort(Enum.uniq(Map.keys(from) ++ Map.keys(to))),
          Map.get(from, key) != Map.get(to, key) do
        item("labels", key, Map.get(from, key), Map.get(to, key))
      end

    Enum.map(fields ++ labels, &attribute(&1, log))
  end

  @impl true
  def validate(document, _stored, _tenant_id) do
    case YamlSource.read(document["source"] || "") do
      {:ok, _document, _text} -> %{}
      {:error, message} -> %{"source" => ["The document is not YAML: #{message}"]}
    end
  end

  @impl true
  def update_attrs(document, base), do: DraftDocument.changed_fields(document, base)

  @impl true
  def refuse_save(_document, _stored, _tenant_id), do: :ok

  @impl true
  def stale?(%Ash.Error.Changes.InvalidArgument{field: :expected_updated_at}), do: true
  def stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  def stale?(_error), do: false

  @impl true
  def topic(tenant_id), do: ApiDefinitions.change_topic(tenant_id)

  @impl true
  def outside({:api_definition_changed, tenant_id, id, _meta}, tenant_id, id) when is_binary(id),
    do: :changed

  def outside({:api_definitions_deleted, tenant_id, ids, _meta}, tenant_id, id)
      when is_binary(id),
      do: if(id in ids, do: :deleted, else: :other)

  def outside(_message, _tenant_id, _id), do: :other

  @impl true
  def noun, do: "API definition"

  defp item(node, field, from, to) do
    %{
      key: Enum.join(["changed", node, field], ":"),
      kind: :changed,
      node: node,
      field: field,
      section: nil,
      from: from,
      to: to,
      by: [],
      at: nil,
      agent: nil
    }
  end

  defp attribute(item, log) do
    entries = Enum.filter(log, &touches?(&1, item))
    by = entries |> Enum.map(& &1["by"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    last = List.last(entries)

    %{
      item
      | by: by,
        at: last && last["at"],
        agent: if(last && last["client_kind"] == "agent", do: last["by"])
    }
  end

  defp touches?(entry, %{node: "meta", field: field}),
    do: entry["type"] == "set_field" and entry["field"] == field

  defp touches?(entry, %{node: "labels", field: key}),
    do: entry["type"] in ["set_label", "remove_label"] and entry["target"] == key
end
