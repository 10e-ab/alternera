defmodule Alternera.ExportImport.FlowDocs do
  @moduledoc """
  The flows of a request or a spec (`Alternera.Landscape.FlowRows`) in an
  export: the systems they name travel by key and the pipeline that runs
  one by name, since no id travels.

  `keyed/2` is the way out, `local/2` the way in. Both take a map of the
  systems (an id to its key on export, a key to its id on import) with
  the pipelines under `:pipelines` (an id to its name, a name to its id).

  A system that the map does not have is kept as it was rather than
  dropped: an empty `from`/`to` means Alternera itself and a missing
  `comes_through` means a direct flow, so dropping would change what the
  flow says. A pipeline the importing tenant has not got leaves the flow
  not built.
  """

  @doc "The flows for a document: each system by key, `pipeline_id` as `pipeline`, the name."
  @spec keyed([map()], map()) :: [map()]
  def keyed(flows, keys) when is_list(flows) do
    names = Map.get(keys, :pipelines, %{})

    for flow <- flows, is_map(flow) do
      flow
      |> Map.delete("pipeline_id")
      |> put_present("pipeline", Map.get(names, flow["pipeline_id"]))
      |> map_systems(keys)
    end
  end

  @doc "The flows of a document for the tenant: each system by id, `pipeline` as `pipeline_id`."
  @spec local([map()], map()) :: [map()]
  def local(flows, ids) when is_list(flows),
    do: for(flow <- flows, is_map(flow), do: flow |> local_pipeline(ids) |> map_systems(ids))

  # A flow's pipeline by name is the tenant's pipeline of that name; one the
  # tenant has not got leaves the flow not built.
  defp local_pipeline(flow, ids) do
    {name, flow} = Map.pop(flow, "pipeline")

    flow
    |> Map.delete("pipeline_id")
    |> put_present(
      "pipeline_id",
      (is_binary(name) && Map.get(ids[:pipelines] || %{}, name)) || nil
    )
  end

  # A flow's `from`, `to` (lists) and `comes_through`, `goes_through`
  # (one each) system, through `keys`.
  defp map_systems(flow, keys) do
    flow =
      Enum.reduce(~w(from to), flow, fn side, flow ->
        if is_list(flow[side]),
          do: Map.put(flow, side, Enum.map(flow[side], &Map.get(keys, &1, &1))),
          else: flow
      end)

    Enum.reduce(~w(comes_through goes_through), flow, fn key, flow ->
      case flow[key] do
        nil -> flow
        ref -> Map.put(flow, key, Map.get(keys, ref, ref))
      end
    end)
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
