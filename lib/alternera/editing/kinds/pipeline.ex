defmodule Alternera.Editing.Kinds.Pipeline do
  @moduledoc """
  Pipelines in an editing session (`Editing.Kind`): `Editing.Document`,
  `Editing.DraftDiff`, the save check of `Pipelines.Validation`, and
  `{:pipeline_changed, _, id, _}` / `{:pipelines_deleted, _, ids, _}` on
  `"pipelines:<tenant_id>"` (`Pipelines.Changes.ClearCacheAfterChange`), of
  which only the session's own pipeline is news.
  """

  @behaviour Alternera.Editing.Kind

  require Logger

  alias Alternera.Editing.Document
  alias Alternera.Editing.DraftDiff
  alias Alternera.Pipelines.CallAnswers
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Validation
  alias Alternera.Testing.PipelineTests
  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Invalid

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
    stored_doc = Document.to_stored(document)

    stored_doc
    # Checked on every edit: a plugin host's round trip would hold each
    # one up, so the save itself makes those checks.
    |> Validation.validate(tenant_id: tenant_id, pipeline: stored, plugin_checks: false)
    |> Map.fetch!(:errors)
    |> Enum.group_by(&(&1.node || &1.field || "pipeline"), & &1.message)
    |> put_no_source(stored_doc, stored, tenant_id)
  end

  # A new pipeline starts with an empty Implementation
  # (`PipelineEditorHost.blank_pipeline/1`). Created enabled with nothing
  # there that makes the response, it would fail every request it matches
  # (`no_response`), so it is not created until a source is picked or it
  # is saved disabled. A saved pipeline keeps `FlowCheck`'s warning only.
  @no_source "Implementation is empty: pick Continue, Upstream or steps that make the response, or save it disabled"

  defp put_no_source(errors, stored_doc, stored, tenant_id) do
    if no_source?(stored_doc, stored, tenant_id),
      do: Map.update(errors, "implementation", [@no_source], &(&1 ++ [@no_source])),
      else: errors
  end

  # A Call step answers through a callee that answers (`CallAnswers`).
  defp no_source?(stored_doc, nil, tenant_id) do
    implementation = Map.get(stored_doc, :implementation) || []

    Map.get(stored_doc, :enabled) != false and Flow.pivot_kind(implementation) == nil and
      not Runner.produces_response?(
        implementation,
        tenant_id |> CallAnswers.for_tenant() |> CallAnswers.answering()
      )
  end

  defp no_source?(_stored_doc, _stored, _tenant_id), do: false

  @impl true
  def update_attrs(document, _base), do: Document.to_stored(document)

  @impl true
  def refuse_save(document, stored, tenant_id) do
    if no_source?(Document.to_stored(document), stored, tenant_id) do
      {:error,
       Invalid.exception(
         errors: [InvalidAttribute.exception(field: :implementation, message: @no_source)]
       )}
    else
      :ok
    end
  end

  @impl true
  def stale?(%Alternera.Pipelines.Errors.StalePipeline{}), do: true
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

  # A saved rename takes the pipeline tests' references to the step along
  # (`Testing.PipelineTests.rename_steps/3`): a stub or a check on a step
  # names it by id. A step renamed to the id of one the save removed is
  # left out: the tests still name the removed step by that id, and moving
  # the renamed one's there would mix the two up. Its tests stay on its old
  # id, so a run shows them as needing a look.
  @impl true
  def saved(%Pipeline{} = before, %Pipeline{} = saved, log) do
    before
    |> Map.take(Flow.keys())
    |> rename_in_tests(log, tenant_id: saved.tenant_id, pipeline_id: saved.id)
  end

  def saved(_before, _saved, _log), do: :ok

  @doc """
  Moves the tests' references for the step renames of a save's `log`, over
  a definition (`before`, atom or string keys): the tests that run on the
  pipeline, or, with `:request_draft_id`, on that draft
  (`Testing.PipelineTests.rename_steps/4`).
  """
  @spec rename_in_tests(map(), [map()], keyword()) :: :ok
  def rename_in_tests(before, log, opts) do
    pipeline_id = Keyword.fetch!(opts, :pipeline_id)
    all = DraftDiff.step_renames(log)
    had = step_ids(before)

    # An id a step had before the save that was not itself renamed away
    # belonged to a step the save removed.
    {onto_removed, renames} =
      Map.split_with(all, fn {_old, new} ->
        MapSet.member?(had, new) and not Map.has_key?(all, new)
      end)

    if map_size(onto_removed) > 0 do
      Logger.warning(
        "Pipeline #{pipeline_id}: tests not moved for steps renamed onto a removed step's id: " <>
          inspect(onto_removed)
      )
    end

    case renames do
      renames when map_size(renames) == 0 ->
        :ok

      renames ->
        PipelineTests.rename_steps(
          Keyword.fetch!(opts, :tenant_id),
          pipeline_id,
          renames,
          Keyword.get(opts, :request_draft_id)
        )
    end
  end

  @impl true
  def in_transaction_context, do: Alternera.Pipelines.in_transaction_context()

  @impl true
  def committed(changeset, saved) do
    Alternera.Pipelines.announce_committed(
      changeset,
      saved,
      get_in(changeset.context, [:private, :actor])
    )
  end

  defp step_ids(definition) do
    Flow.keys()
    |> Enum.flat_map(
      &Node.ids(Map.get(definition, &1) || Map.get(definition, Atom.to_string(&1)) || [])
    )
    |> MapSet.new()
  end
end
