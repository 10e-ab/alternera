defmodule AlterneraProxyWeb.PipelinesLive.LoopPipeline do
  @moduledoc """
  **Make it a pipeline** on a For each or an Async that holds its own steps, for the
  pipeline editor (`Editor`) and the flow (`FlowStepEditor`).

  `create/3` saves those steps as a private pipeline of the tenant at once:
  they become Implementation's own steps, with the ids they have. The new
  pipeline declares no parameters, so it reads the loop's input rows (and
  `item` and `index`) as it reads any input (`Pipelines.CallInputs`), and
  the rows stay on the step. It takes the calling pipeline's host and
  `host` label, as a helper pipeline should (`Pipelines.Private`).

  The step's change goes into the draft like any other: `call_settings/2`
  gives its settings. So the pipeline exists before the draft is saved; a
  discarded draft takes it away again (`Pipelines.LoopOrphans`, by its
  `LoopOrphans.label/1`) while nothing else uses it.
  """

  require Logger

  alias AlterneraProxy.Pipelines.LoopOrphans
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.PathLabel
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Private

  @host_label "host"

  @doc """
  Creates the private pipeline of `loop`, a stored For each or Async
  (string keys).
  `source` is the calling pipeline's `name`, `host_pattern` and `labels`;
  `opts` its `tenant_id` and `actor`. `{:error, message}` says why not, and
  logs it.
  """
  @spec create(map(), map(), keyword()) :: {:ok, Pipeline.t()} | {:error, String.t()}
  def create(%{"steps" => steps} = loop, source, opts) when is_list(steps) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    actor = Keyword.fetch!(opts, :actor)

    with {:ok, name} <- free_name(base_name(loop, source), tenant_id, actor) do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant_id,
          name: name,
          host_pattern: host(source),
          private: true,
          before: [],
          implementation: steps,
          after: [],
          on_error: [],
          labels: labels(source, loop)
        },
        actor: actor,
        tenant: tenant_id
      )
      |> Ash.create()
      |> case do
        {:ok, pipeline} ->
          {:ok, pipeline}

        {:error, error} ->
          Logger.warning(
            "Pipeline editor: #{kind_name(loop)} #{loop["id"]} not made a pipeline: #{inspect(error)}"
          )

          {:error, "Not made a pipeline: " <> AlterneraProxy.ErrorMessage.human(error)}
      end
    end
  end

  def create(loop, _source, _opts) do
    Logger.warning("Pipeline editor: #{inspect(Map.get(loop, "id"))} holds no steps to extract")
    {:error, "This #{kind_name(loop)} holds no steps."}
  end

  @doc """
  A For each's or Async's settings once it calls or starts `pipeline`
  instead of holding its steps.
  """
  @spec call_settings(map(), map()) :: map()
  def call_settings(settings, pipeline) do
    settings
    |> Map.put("inline", false)
    |> Map.put("pipeline_id", to_string(pipeline.id))
  end

  defp base_name(loop, source) do
    case String.trim(source[:name] || "") do
      "" -> "#{kind_name(loop)} #{loop["id"]}"
      name -> "#{name} #{loop["id"]}"
    end
  end

  defp kind_name(loop) do
    case Node.step_kind(loop) do
      "async" -> "Async"
      _for_each -> "For each"
    end
  end

  defp host(source) do
    case String.trim(source[:host_pattern] || "") do
      "" -> "*"
      host -> host
    end
  end

  # What a private pipeline carries to group with its callers: the
  # `[private]` path, and the host label when the caller has one.
  defp labels(source, loop) do
    labels = source[:labels] || %{}

    labels
    |> Map.take([@host_label])
    |> Map.put(PathLabel.key(), Private.path_label())
    |> Map.merge(LoopOrphans.label(Node.step_kind(loop)))
  end

  # A pipeline's name is unique in its tenant.
  defp free_name(base, tenant_id, actor) do
    Pipeline
    |> Ash.Query.select([:name])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        taken = MapSet.new(pipelines, & &1.name)

        name =
          2
          |> Stream.iterate(&(&1 + 1))
          |> Stream.map(&"#{base} #{&1}")
          |> then(&Stream.concat([base], &1))
          |> Enum.find(&(not MapSet.member?(taken, &1)))

        {:ok, name}

      {:error, error} ->
        Logger.error("Pipeline editor: the tenant's pipeline names not read: #{inspect(error)}")
        {:error, "The tenant's pipelines could not be read."}
    end
  end
end
