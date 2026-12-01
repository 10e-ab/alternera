defmodule AlterneraProxy.Pipelines.Runner.Result do
  @moduledoc """
  What a run of a pipeline's steps comes back with (`Pipelines.Runner`).

    * `status` — `:cont` when every step that ran let the message go on,
      `:respond` when a step answered the exchange (`answer`), `:error`
      when a failure no `try` caught ended the walk (`error`).
    * `message` — the request or response head as the steps left it (a
      head phase); in a body phase, the head is unchanged and `body`
      holds the body as the steps left it.
    * `body`, `content_type` — a body phase's body and content type.
    * `answer` — `%{status, headers, body, content_type}` when `:respond`.
    * `error` — a `Runner.Error` when `:error`.
    * `directives` — the handling instructions the steps returned, the last
      step to set a key winning (`Runner.merge_directives/1`).
    * `outcomes` — one per step the walk visited, in execution order, each
      keyed by the step's `id` and its `path` in the tree.
    * `exchange` — the exchange as the steps left it (`Runner.exchange/1`).
    * `header_names` — the lower-case form of each header name of `message`
      that is not in lower case, `lower => name as spelled`
      (`Plugin.Location.header_names/1`): the names a step wrote, each
      lower-cased once when the step was prepared. A door takes a name's
      lower-case form from here instead of lower-casing it again, and
      sends the name as the step spelled it.
  """

  defstruct status: :cont,
            message: nil,
            body: nil,
            content_type: nil,
            answer: nil,
            error: nil,
            directives: %{},
            outcomes: [],
            exchange: nil,
            header_names: %{}

  @type answer :: %{
          required(:status) => 100..599,
          required(:headers) => [{String.t(), String.t()}],
          required(:body) => binary() | AlterneraProxy.Plugin.Body.t(),
          optional(:trailers) => [{String.t(), String.t()}],
          optional(:content_type) => String.t() | nil
        }

  @type t :: %__MODULE__{
          status: :cont | :respond | :error,
          message: map() | nil,
          body: binary() | nil,
          content_type: String.t() | nil,
          answer: answer() | nil,
          error: AlterneraProxy.Pipelines.Runner.Error.t() | nil,
          directives: map(),
          outcomes: [map()],
          exchange: map() | nil,
          header_names: %{optional(String.t()) => String.t()}
        }

  @doc "Whether the walk ended the exchange's steps (an answer or an uncaught error)."
  @spec stopped?(t()) :: boolean()
  def stopped?(%__MODULE__{status: status}), do: status != :cont

  @doc """
  The part of a result the codecs act on, as it travels in a request's
  `:pipeline_result` and in `ExchangeMetadata`'s `result`: `status`, `answer`,
  `error`, the id of the pipeline (and step) it happened in, and
  `handled_by`, the pipeline whose On error answered (nil here: a walk's
  own result was not handled).
  """
  @spec summary(t(), String.t() | nil) :: map()
  def summary(%__MODULE__{} = result, pipeline_id) do
    %{
      status: result.status,
      answer: result.answer,
      error: result.error,
      pipeline_id: pipeline_id,
      step_id: step_id(result),
      handled_by: nil,
      own: own?(result),
      below: below(result)
    }
    |> put_answered_by(result)
  end

  # A Response cache step's hit answers as the cache (`answered_by:
  # "cache"`), as a container's does (its summary's `cache`).
  defp put_answered_by(summary, %__MODULE__{status: :respond, outcomes: outcomes}) do
    case outcomes |> Enum.reverse() |> Enum.find(&(Map.get(&1, :outcome) == :responded)) do
      %{summary: %{cache: %{status: "hit"}}} -> Map.put(summary, :answered_by, "cache")
      _other -> summary
    end
  end

  defp put_answered_by(summary, _result), do: summary

  # The Close a refused Throttle or Circuit breaker step skipped to
  # (`Runner.skipped_to/1`).
  defp below(%__MODULE__{status: :respond, outcomes: outcomes}),
    do:
      outcomes
      |> Enum.reverse()
      |> Enum.find(&(Map.get(&1, :outcome) == :responded))
      |> skipped_to()

  defp below(_result), do: nil

  defp skipped_to(%{summary: %{skipped_to: path}}) when is_binary(path), do: path
  defp skipped_to(_outcome), do: nil

  # A Respond among the Implementation's own steps made the pipeline's
  # response, so the pipeline's After runs on it (`Runner`'s
  # `answered_own`); one in Before answered early.
  defp own?(%__MODULE__{status: :respond, outcomes: outcomes}) do
    case Enum.find(Enum.reverse(outcomes), &(Map.get(&1, :outcome) == :responded)) do
      %{path: "implementation/" <> _rest} -> true
      %{summary: %{skipped_to: path}} when is_binary(path) -> true
      _ -> false
    end
  end

  defp own?(_result), do: false

  defp step_id(%__MODULE__{status: :error, error: %{step_id: step_id}}), do: step_id

  defp step_id(%__MODULE__{status: :respond, outcomes: outcomes}) do
    case Enum.find(Enum.reverse(outcomes), &(Map.get(&1, :outcome) == :responded)) do
      %{id: id} -> id
      _ -> nil
    end
  end

  defp step_id(_result), do: nil
end
