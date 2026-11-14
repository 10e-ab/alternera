defmodule AlterneraProxy.Pipelines.CallAnswers do
  @moduledoc """
  Whether a pipeline answers when another one calls it. A call runs the
  callee's own Implementation steps (its Continue or Upstream skipped) on
  the caller's message, so a Respond or Fail there, or any step that makes
  a response (`Runner.produces_response?/2`), answers the caller too; so
  does a Call there to a pipeline that answers, to the runner's call depth.
  A callee that is disabled or missing answers nothing: the call fails
  `not_found`.

  An Implementation of own steps whose only answer comes through a Call
  is no `no_response` pipeline. `Pipelines.FlowCheck`'s save warning, the
  editor's refusal to create a pipeline that cannot answer
  (`Editing.Kinds.Pipeline`) and the Implementation state the editor and
  `Pipelines.Preview` show all ask through a lookup from here:
  `for_tenant/1` reads each callee as it is stored, `from_summaries/1`
  answers from summaries a page has already read (`summary/1`).
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Step

  @typedoc """
  What a call needs to know of a callee: whether it is enabled, whether its
  own Implementation steps make a response, and the pipelines its
  Implementation's Call steps name.
  """
  @type summary :: %{enabled: boolean(), answers?: boolean(), calls: [String.t()]}

  @typedoc "A callee's summary by its id, nil when there is none."
  @type lookup :: (String.t() -> summary() | nil)

  @doc "The summary of a stored pipeline or a map with its fields."
  @spec summary(map()) :: summary()
  def summary(pipeline) do
    implementation = List.wrap(field(pipeline, :implementation))

    %{
      enabled: field(pipeline, :enabled) != false,
      answers?: Runner.produces_response?(implementation),
      calls: calls(implementation)
    }
  end

  defp calls(implementation) do
    for step <- implementation |> Node.without_inline() |> Node.steps_in(skip_disabled: true),
        Step.enabled?(step),
        id = Runner.call_target_id(step),
        is_binary(id),
        uniq: true,
        do: id
  end

  @doc """
  The `callee_answers` function for `Runner.produces_response?/2`: whether
  the pipeline of an id answers a call, by `lookup`.
  """
  @spec answering(lookup()) :: (String.t() -> boolean())
  def answering(lookup), do: &answers?(lookup, &1)

  @doc "Whether the pipeline `id` answers a call, by `lookup`."
  @spec answers?(lookup(), String.t()) :: boolean()
  def answers?(lookup, id), do: answers?(lookup, id, MapSet.new())

  defp answers?(lookup, id, seen) do
    if not is_binary(id) or MapSet.member?(seen, id) or
         MapSet.size(seen) >= Runner.max_call_depth() do
      false
    else
      case lookup.(id) do
        %{enabled: true, answers?: true} ->
          true

        %{enabled: true, calls: calls} ->
          Enum.any?(calls, &answers?(lookup, &1, MapSet.put(seen, id)))

        _disabled_or_missing ->
          false
      end
    end
  end

  @doc "A lookup over summaries already read, by pipeline id."
  @spec from_summaries(%{String.t() => summary()}) :: lookup()
  def from_summaries(summaries), do: &Map.get(summaries, &1)

  @doc """
  A lookup that reads each callee of `tenant_id` as it is stored, when
  asked: a pipeline without a Call step in its Implementation asks
  nothing. A read that fails is logged and answers nothing.
  """
  @spec for_tenant(String.t() | nil) :: lookup()
  def for_tenant(nil), do: fn _id -> nil end

  def for_tenant(tenant_id) do
    fn id ->
      # A name that is no id is refused by the save's own call check.
      if match?({:ok, _}, Ecto.UUID.cast(id)), do: read_summary(tenant_id, id)
    end
  end

  defp read_summary(tenant_id, id) do
    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :enabled, :implementation])
    |> Ash.read_one(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, %Pipeline{} = callee} ->
        summary(callee)

      {:ok, nil} ->
        nil

      {:error, error} ->
        Logger.warning(
          "Called pipeline #{id} of tenant #{tenant_id} not read for its answer: " <>
            inspect(error)
        )

        nil
    end
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, to_string(key)))
end
