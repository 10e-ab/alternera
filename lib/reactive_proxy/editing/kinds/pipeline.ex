defmodule ReactiveProxy.Editing.Kinds.Pipeline do
  @moduledoc """
  Pipelines in an editing session (`Editing.Kind`): `Editing.Document`,
  `Editing.DraftDiff`, the save check of `Pipelines.Validation`, and
  `{:pipeline_changed, _}` / `{:pipelines_deleted, _}` on
  `"pipelines:<tenant_id>"` (`Pipelines.Changes.ClearCacheAfterChange`).
  """

  @behaviour ReactiveProxy.Editing.Kind

  alias ReactiveProxy.Editing.Document
  alias ReactiveProxy.Editing.DraftDiff
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Validation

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
  def stale?(%ReactiveProxy.Pipelines.Errors.StalePipeline{}), do: true
  def stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  def stale?(_error), do: false

  @impl true
  def topic(tenant_id), do: "pipelines:#{tenant_id}"

  @impl true
  def outside({:pipeline_changed, tenant_id}, tenant_id), do: :changed
  def outside({:pipelines_deleted, tenant_id}, tenant_id), do: :deleted
  def outside(_message, _tenant_id), do: :other

  @impl true
  def noun, do: "pipeline"
end
