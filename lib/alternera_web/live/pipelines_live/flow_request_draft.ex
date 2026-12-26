defmodule AlterneraWeb.PipelinesLive.FlowRequestDraft do
  @moduledoc """
  The flow of a request's draft of a pipeline (`Pipelines.RequestDraft`), in
  place of the pipeline's own: `?request_draft=<request id>` on the flow page
  and in the Workbench's key.

  The flow keeps one shape for both. `lay_over/3` puts the draft's definition
  over the pipeline read and marks it (`of/1`); everything that draws,
  edits or tests the flow works from that pipeline, and what differs asks
  for the mark:

    * the editing session is the draft's (`key/1`), so Save writes the
      draft row and never the pipeline;
    * Tests adds the tests the request's draft holds, and runs on the
      request's drafts (`FlowTests`);
    * what is the live pipeline's alone is not offered: Alerts, Executions
      and History, its triggers and API section, the replay, and anything
      that writes to a pipeline outside the editing session (a step's kept
      output, Make it a pipeline, another pipeline's step).

  A draft of a request no longer open (declined) is shown read only.
  """

  alias Alternera.Editing.Sessions
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Flow
  alias Alternera.Pipelines.RequestDraft

  @typedoc "`Intakes.Drafts`'s entry: the draft, its request, its pipeline as saved."
  @type entry :: Drafts.entry()

  @doc "The request's draft a flow (its state) or a pipeline is of; nil for the pipeline itself."
  @spec of(term()) :: entry() | nil
  def of(%{pipeline: %{} = pipeline}), do: of(pipeline)
  def of(%{__metadata__: %{request_draft: %{} = entry}}), do: entry
  def of(_other), do: nil

  @doc "Whether a flow or a pipeline is a request's draft (`of/1`)."
  @spec draft?(term()) :: boolean()
  def draft?(state), do: of(state) != nil

  @doc "Whether the flow draws the request's draft itself, not a revision of the live pipeline."
  @spec drawn?(term()) :: boolean()
  def drawn?(%{executions: %{home: %{}}}), do: false
  def drawn?(state), do: draft?(state)

  @doc "What `FlowState.read/4` and `read_revision/5` take to read `state` again as it is drawn."
  @spec read_opts(term()) :: keyword()
  def read_opts(state) do
    id = request_id(state)
    if drawn?(state), do: [request_draft: id], else: [beside_draft: id]
  end

  @doc "The draft row a test run or a new test is given (`PipelineTests`), or nil."
  @spec row(term()) :: RequestDraft.t() | nil
  def row(state) do
    case of(state) do
      %{draft: draft} -> draft
      nil -> nil
    end
  end

  @doc "The id of the request whose draft it is, or nil."
  @spec request_id(term()) :: String.t() | nil
  def request_id(state) do
    case of(state) do
      %{request: %{id: id}} -> id
      nil -> nil
    end
  end

  @doc """
  `pipeline`, read as `user`, as the draft request `request_id` holds of it;
  as it is for nil. `{:error, :no_draft}` when the request holds none.
  """
  @spec lay_over(map(), String.t() | nil, term()) ::
          {:ok, map()} | {:error, :no_draft | term()}
  def lay_over(pipeline, nil, _user), do: {:ok, pipeline}

  def lay_over(pipeline, request_id, user) do
    with {:ok, entry} <- entry(pipeline, request_id, user),
         do: {:ok, entry.draft |> RequestDraft.pipeline(pipeline) |> put_entry(entry)}
  end

  @doc "`pipeline` as it is, marked as drawn from the request's draft of it (`of/1`)."
  @spec mark(map(), String.t() | nil, term()) :: {:ok, map()} | {:error, :no_draft | term()}
  def mark(pipeline, nil, _user), do: {:ok, pipeline}

  def mark(pipeline, request_id, user) do
    with {:ok, entry} <- entry(pipeline, request_id, user), do: {:ok, put_entry(pipeline, entry)}
  end

  defp put_entry(pipeline, entry),
    do: %{pipeline | __metadata__: Map.put(pipeline.__metadata__ || %{}, :request_draft, entry)}

  defp entry(pipeline, request_id, user) do
    case Drafts.fetch(request_id, to_string(pipeline.id), user, pipeline.tenant_id) do
      {:ok, entry} ->
        {:ok, entry}

      {:error, :not_found} ->
        {:error, :no_draft}

      # Logged by `Drafts.fetch/4`.
      {:error, error} ->
        {:error, error}
    end
  end

  @doc "The request whose drafts a send runs, `%{id:, title:}`, or nil for the pipeline itself."
  @spec replay_summary(term()) :: %{id: String.t(), title: String.t()} | nil
  def replay_summary(state) do
    case of(state) do
      %{request: %{id: id, title: title}} -> %{id: id, title: title}
      nil -> nil
    end
  end

  @doc "The editing session's key of a pipeline: the draft's for a request's draft."
  @spec key(map()) :: Sessions.key()
  def key(%{tenant_id: tenant_id, id: id} = pipeline) do
    case row(pipeline) do
      nil -> Sessions.key(tenant_id, :pipeline, to_string(id))
      draft -> Sessions.key(tenant_id, :request_draft, to_string(draft.id))
    end
  end

  @doc "Whether the draft may be changed: its request is still open. True for a pipeline."
  @spec open?(term()) :: boolean()
  def open?(state) do
    case of(state) do
      nil -> true
      %{request: %{status: status}} -> status in Flow.open()
    end
  end

  @doc "What a save of the draft says; nil for a pipeline."
  @spec saved_message(term()) :: String.t() | nil
  def saved_message(state) do
    case of(state) do
      nil -> nil
      %{request: request} -> "Saved to the draft of #{request.title}. Nothing is live."
    end
  end

  @doc "What is said when the draft was discarded while it was open."
  @spec gone_message(term()) :: String.t()
  def gone_message(state) do
    case of(state) do
      nil -> "The draft was discarded."
      %{request: request} -> "The draft of #{request.title} was discarded."
    end
  end

  @doc "Why the draft does not take `what`, which writes to the live pipelines at once."
  @spec refusal(String.t()) :: String.t()
  def refusal(what),
    do: "#{what} changes live pipelines at once, so it is not offered in a request's draft."
end
