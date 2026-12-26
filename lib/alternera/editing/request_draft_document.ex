defmodule Alternera.Editing.RequestDraftDocument do
  @moduledoc """
  The working copy of a request's draft of a pipeline: a pipeline document
  (`Editing.Document`) built from the definition the draft row holds
  (`Pipelines.RequestDraft`). Every operation is the pipeline's.
  """

  alias Alternera.Editing.Document
  alias Alternera.Pipelines.RequestDraft

  @doc "The document of a stored draft."
  @spec from_stored(RequestDraft.t()) :: Document.t()
  def from_stored(%RequestDraft{definition: definition}), do: Document.from_stored(definition)

  defdelegate new(fields \\ %{}), to: Document
  defdelegate to_stored(document), to: Document
  defdelegate apply(document, op), to: Document
end
