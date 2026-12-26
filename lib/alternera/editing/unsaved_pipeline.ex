defmodule Alternera.Editing.UnsavedPipeline do
  @moduledoc """
  A saved pipeline with the unsaved edits of its shared draft
  (`Editing.Draft`) laid over it, as a run takes it: what **Send request**
  runs for "Unsaved changes". Nothing is written.

  The draft row holds every edit made so far (the session writes it before it
  tells anyone), so no session has to be running. A draft the save would refuse
  is refused here with the same messages, and never runs as the saved pipeline.
  """

  alias Alternera.Editing.Document
  alias Alternera.Editing.Draft
  alias Alternera.Editing.Kinds
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft

  require Logger

  @type refusal :: :none | :disabled | :private | {:invalid, [String.t()]} | :unread

  @doc "`stored`, as `user` read it, with its draft's edits, read as `user` too."
  @spec read(Pipeline.t(), term()) :: {:ok, Pipeline.t()} | {:error, refusal()}
  def read(%Pipeline{id: id, tenant_id: tenant_id} = stored, user) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :pipeline, document_id: to_string(id)})
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, %{dirty: true} = draft} ->
        lay_over(stored, draft)

      {:ok, _none_or_clean} ->
        {:error, :none}

      {:error, error} ->
        Logger.error("The draft of pipeline #{id} was not read: #{inspect(error)}")
        {:error, :unread}
    end
  end

  # A draft written before a field existed takes the stored one's, as its
  # session does (`Editing.Session`).
  defp lay_over(stored, draft) do
    document = stored |> Document.from_stored() |> Map.merge(draft.document)
    attrs = document |> Document.to_stored() |> RequestDraft.attrs()

    case document |> Kinds.Pipeline.validate(stored, stored.tenant_id) |> messages() do
      [] -> runnable(stored |> struct(attrs) |> Map.put(:updated_at, draft.updated_at))
      messages -> {:error, {:invalid, messages}}
    end
  end

  defp messages(errors), do: errors |> Map.values() |> List.flatten() |> Enum.uniq()

  defp runnable(%{private: true}), do: {:error, :private}
  defp runnable(%{enabled: false}), do: {:error, :disabled}
  defp runnable(pipeline), do: {:ok, pipeline}
end
