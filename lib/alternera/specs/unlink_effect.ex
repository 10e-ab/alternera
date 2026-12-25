defmodule Alternera.Specs.UnlinkEffect do
  @moduledoc """
  What unlinking something from a spec takes with it, read before the
  unlink so a person or the assistant is told first: `%{scenarios:,
  flows:, data:}`.

  A pipeline takes its tests off the spec's scenarios
  (`Specs.Changes.DropProvingTests`): `scenarios` lists the scenarios
  that have such a test. A system takes the flows that name it and the
  data rows that come from or go to it (`Specs.Writing.unlink/5`):
  `flows` and `data` list them. An API definition takes nothing.
  """

  alias Alternera.Specs.Reading
  alias Alternera.Specs.Spec
  alias Alternera.Specs.Targets
  alias Alternera.Specs.Writing

  @type scenario :: %{
          scenario_id: String.t(),
          text: String.t(),
          tests: integer(),
          left: integer()
        }

  @type t :: %{
          scenarios: [scenario()],
          flows: [%{id: String.t(), name: String.t()}],
          data: [%{id: String.t(), what: String.t()}]
        }

  @nothing %{scenarios: [], flows: [], data: []}

  @doc "Whether an effect takes nothing along."
  @spec none?(t()) :: boolean()
  def none?(effect), do: effect == @nothing

  @doc """
  What goes with the link: the scenarios that have a test of the pipeline
  (with how many tests go and how many stay), or the flows and data rows
  that use the system.
  """
  @spec of(String.t(), term(), String.t(), atom() | String.t(), String.t()) ::
          {:ok, t()} | {:error, term()}
  def of(tenant_id, actor, spec_id, kind, target_id) do
    case Targets.parse_kind(kind) do
      :pipeline -> of_pipeline(tenant_id, actor, spec_id, target_id)
      :system -> of_system(tenant_id, actor, spec_id, target_id)
      nil -> {:error, "A spec links to a system, a pipeline or an api_definition."}
      _other -> {:ok, @nothing}
    end
  end

  defp of_pipeline(tenant_id, actor, spec_id, pipeline_id) do
    case Reading.get(tenant_id, actor, spec_id) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, view} -> {:ok, %{@nothing | scenarios: rows(view, pipeline_id)}}
      {:error, error} -> {:error, error}
    end
  end

  defp of_system(tenant_id, actor, spec_id, system_id) do
    with {:ok, view} <- found(Reading.get(tenant_id, actor, spec_id)),
         %Spec{} = spec = view.spec,
         link = Enum.find(view.participants, &(to_string(&1.id) == to_string(system_id))),
         kept = %{target_id: system_id, target_name: link && link.name},
         {:ok, using} <- Writing.using(spec, kept) do
      {:ok,
       %{
         @nothing
         | flows: Enum.map(using.flows, &%{id: &1["id"], name: &1["name"]}),
           data: Enum.map(using.data, &%{id: &1["id"], what: &1["what"]})
       }}
    end
  end

  defp found({:ok, nil}), do: {:error, :not_found}
  defp found(result), do: result

  defp rows(view, pipeline_id) do
    for feature <- view.features,
        %{scenario: scenario, tests: tests} <- feature.scenarios,
        going = Enum.count(tests, &(&1.pipeline_id == pipeline_id)),
        going > 0 do
      %{
        scenario_id: scenario.id,
        text: scenario.text,
        tests: going,
        left: length(tests) - going
      }
    end
  end
end
