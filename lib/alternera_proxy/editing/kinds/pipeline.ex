defmodule AlterneraProxy.Editing.Kinds.Pipeline do
  @moduledoc """
  Pipelines in an editing session (`Editing.Kind`): `Editing.Document`,
  `Editing.DraftDiff`, the save check of `Pipelines.Validation`, and
  `{:pipeline_changed, _, id, _}` / `{:pipelines_deleted, _, ids, _}` on
  `"pipelines:<tenant_id>"` (`Pipelines.Changes.ClearCacheAfterChange`), of
  which only the session's own pipeline is news.
  """

  @behaviour AlterneraProxy.Editing.Kind

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Editing.DraftDiff
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Validation

  @impl true
  def resource, do: Pipeline

  @impl true
  def version_resource, do: Pipeline.Version

  @impl true
  def document, do: Document

  @impl true
  def draft_diff(base, draft, log), do: DraftDiff.diff(base, draft, log)

  @impl true
  def validate(document, stored, tenant_id) do
    document
    |> Document.to_stored()
    |> Validation.validate(tenant_id: tenant_id, pipeline: stored)
    |> Map.fetch!(:errors)
    |> Enum.group_by(&(&1.node || &1.field || "pipeline"), & &1.message)
  end

  @impl true
  def update_attrs(document, _base), do: Document.to_stored(document)

  @impl true
  def refuse_save(_document), do: :ok

  @impl true
  def stale?(%AlterneraProxy.Pipelines.Errors.StalePipeline{}), do: true
  def stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  def stale?(_error), do: false

  @impl true
  def topic(tenant_id), do: "pipelines:#{tenant_id}"

  @impl true
  def outside({:pipeline_changed, tenant_id, id, _meta}, tenant_id, id) when is_binary(id),
    do: :changed

  def outside({:pipelines_deleted, tenant_id, ids, _meta}, tenant_id, id) when is_binary(id),
    do: if(id in ids, do: :deleted, else: :other)

  def outside(_message, _tenant_id, _id), do: :other

  @impl true
  def noun, do: "pipeline"
end
