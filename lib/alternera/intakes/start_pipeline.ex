defmodule Alternera.Intakes.StartPipeline do
  @moduledoc """
  Starts the pipeline of a request's flow that has none yet: a new one, turned
  off, or one that exists, named on the flow and taken as the request's draft.

  A new pipeline is blank and turned off, so no traffic runs it. Its draft has
  it turned on: making the draft live is what puts it in use. Without a host it
  is private, which matches nothing, whatever it is turned to.

  The three writes are made one after another. A pipeline that could not be
  named on the flow is deleted again. One that was named but not taken as a
  draft stays named: the request's next step is then to create the draft.
  """

  require Logger

  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.FlowPath
  alias Alternera.Pipelines.Pipeline

  @typedoc "What to start: `{:new, name, host}` (the host may be empty) or `{:existing, pipeline id}`."
  @type what :: {:new, String.t(), String.t()} | {:existing, String.t()}

  @type refusal :: :not_started | :flow_changed | :no_name | {:no_draft, term()}

  @doc "The request's flows that name no pipeline, each with its place among them all."
  @spec flows(Intake.t()) :: [{map(), non_neg_integer()}]
  def flows(request) do
    request.flows
    |> List.wrap()
    |> Enum.with_index()
    |> Enum.reject(fn {flow, _at} -> FlowPath.named?(flow) end)
  end

  @doc """
  Starts `what` for `flow`, as the caller read it, and gives the pipeline's id.
  `{:no_draft, error}`: the flow names the pipeline, only its draft is missing.
  `refusal/1` says a refusal in words.
  """
  @spec run(Intake.t(), term(), map(), what()) ::
          {:ok, String.t()} | {:error, refusal() | term()}
  def run(%Intake{} = request, actor, flow, what) do
    result =
      with :ok <- started(request),
           {:ok, at} <- place(request, flow),
           {:ok, pipeline_id, new} <- pipeline(request, actor, what),
           {:ok, request} <- name(request, actor, at, pipeline_id, new),
           :ok <- draft(request, actor, pipeline_id, new) do
        {:ok, pipeline_id}
      end

    with {:error, error} <- result do
      Logger.warning("Requests: no pipeline started for #{request.id}: #{inspect(error)}")
      result
    end
  end

  @doc "A refusal of `run/4` as the page says it; nil for any other error."
  @spec refusal(term()) :: String.t() | nil
  def refusal(:not_started), do: "The work on this request has not begun, or it has ended."

  def refusal(:flow_changed),
    do: "The flow was changed or got a pipeline meanwhile. Close this and look at it again."

  def refusal(:no_name), do: "Give the pipeline a name."

  def refusal({:no_draft, error}) do
    why = if text = Drafts.refusal(error), do: " " <> text, else: ""

    "The flow names the pipeline now, but its draft was not created.#{why} Create it from the next step."
  end

  def refusal(other), do: Drafts.refusal(other)

  defp started(%{status: :in_progress}), do: :ok
  defp started(_request), do: {:error, :not_started}

  defp place(request, flow) do
    case Enum.find(flows(request), fn {row, _at} -> row == flow end) do
      {_row, at} -> {:ok, at}
      nil -> {:error, :flow_changed}
    end
  end

  defp pipeline(_request, _actor, {:existing, id}), do: {:ok, id, nil}

  defp pipeline(request, actor, {:new, name, host}) do
    host = String.trim(host)

    attrs = %{
      tenant_id: request.tenant_id,
      name: String.trim(name),
      host_pattern: if(host == "", do: "*", else: host),
      private: host == "",
      enabled: false,
      # A blank canvas, as the editor starts one.
      implementation: []
    }

    if attrs.name == "" do
      {:error, :no_name}
    else
      with {:ok, pipeline} <-
             Ash.create(Pipeline, attrs, actor: actor, tenant: request.tenant_id),
           do: {:ok, to_string(pipeline.id), pipeline}
    end
  end

  defp name(request, actor, at, pipeline_id, new) do
    flows = List.update_at(request.flows, at, &Map.put(&1, "pipeline_id", pipeline_id))

    with {:error, error} <- Submissions.plan(request, actor, %{flows: flows}) do
      if new, do: undo(new, actor)
      {:error, error}
    end
  end

  defp undo(pipeline, actor) do
    case Ash.destroy(pipeline, actor: actor, tenant: pipeline.tenant_id) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "Requests: pipeline #{pipeline.id}, started and not named on its flow, was not " <>
            "deleted: #{inspect(error)}"
        )
    end
  end

  # Another flow of the request may have its draft already.
  defp draft(request, actor, pipeline_id, new) do
    case Drafts.take(request, pipeline_id, actor, turned_on: new != nil) do
      {:ok, _draft} -> :ok
      {:error, :already_taken} -> :ok
      {:error, error} -> {:error, {:no_draft, error}}
    end
  end
end
