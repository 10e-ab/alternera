defmodule AlterneraProxy.Pipelines.ContextRefs do
  @moduledoc """
  The context names a pipeline's stored lists read and write (spec 063
  FR-022, FR-023), what the save checks (`Changes.ValidateDeclarations`).

  A read is a `context` location (`{"in": "context", "name": …}`)
  anywhere but a To row's `to` or a step's `target`, a `context`
  condition, a `${context.<name>}` template and a Script's
  `context.<name>` or `context["<name>"]` (`Script.Reads`). A Script
  that reads the whole `context` table names nothing, which only
  `node_use/1` reports.

  A write is a `context` location as a To row's `to` or a step's
  `target` (`Pipelines.Nesting`'s walker, place `"context"`).
  """

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Plugins.Script.Reads

  @typedoc """
  What one node does with context itself: the names it reads and writes,
  sorted, and `whole?` when a Script uses the `context` table as a whole.
  """
  @type context_use :: %{reads: [String.t()], writes: [String.t()], whole?: boolean()}

  @template ~r/\$\{context\.([A-Za-z_][A-Za-z0-9_]{0,63})(?:\.([^}]*))?\}/

  @doc "The context names `lists` (a pipeline's sections) read, sorted."
  @spec reads(map()) :: [String.t()]
  def reads(lists) when is_map(lists) do
    Flow.keys()
    |> Enum.flat_map(&node_reads(Flow.get(lists, &1), &1))
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  The context names each node of `nodes` reads itself, as `{node, names}`
  for the nodes that read any, depth first; `node` is its id or its path
  under `section`.
  """
  @spec node_reads([map()] | term(), atom() | String.t()) :: [{String.t(), [String.t()]}]
  def node_reads(nodes, section) when is_list(nodes) do
    nodes
    |> Node.walk(section, fn node, path ->
      {Node.id(node) || path, own_reads(node, script_analysis(node))}
    end)
    |> Enum.reject(fn {_node, names} -> names == [] end)
  end

  def node_reads(_other, _section), do: []

  @doc """
  What `node` does with context itself, the steps inside a container left
  to their own calls: what the flow's nodes show (`FlowGraph`). A name
  still blank in a draft is left out.
  """
  @spec node_use(map()) :: context_use()
  def node_use(node) when is_map(node) do
    analysis = script_analysis(node)

    %{
      reads: node |> own_reads(analysis) |> List.delete(""),
      writes: node |> Nesting.own_writes("context") |> List.delete(""),
      whole?: analysis != nil and Reads.reads_whole_context?(analysis)
    }
  end

  @doc "The context names `lists` (a pipeline's sections) write, sorted."
  @spec writes(map()) :: [String.t()]
  def writes(lists) when is_map(lists) do
    lists |> write_sites() |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.sort()
  end

  @doc """
  Every place `lists` write a context name: `%{name, section, node,
  path}`, `node` the writing node's id or path, `path` its path.
  """
  @spec write_sites(map()) :: [
          %{name: String.t(), section: atom(), node: String.t(), path: String.t()}
        ]
  def write_sites(lists) when is_map(lists) do
    for section <- Flow.keys(),
        {node, path, names} <-
          Nesting.place_writes_at(Flow.get(lists, section), section, "context"),
        name <- names,
        do: %{name: name, section: section, node: node, path: path}
  end

  @doc """
  Whether two node paths can never both run: they part in two branches of
  one choice (`branch:<i>` or `otherwise`).
  """
  @spec exclusive?(String.t(), String.t()) :: boolean()
  def exclusive?(a, b) do
    case part(String.split(a, "/"), String.split(b, "/")) do
      {x, y} -> x != y and branch?(x) and branch?(y)
      nil -> false
    end
  end

  defp part([same | a], [same | b]), do: part(a, b)
  defp part([x | _a], [y | _b]), do: {x, y}
  defp part(_a, _b), do: nil

  defp branch?("branch:" <> _index), do: true
  defp branch?("otherwise"), do: true
  defp branch?(_segment), do: false

  defp own_reads(node, analysis) when is_map(node) do
    names =
      case Node.type(node) do
        :step ->
          settings_reads(get(node, "settings")) ++ script_reads(analysis)

        :choice ->
          settings_reads(without_steps(get(node, "branches")))

        :try ->
          settings_reads(without_steps(get(node, "catches")))

        :cache ->
          settings_reads(Map.take(node, ["key", "skip_lookup_when", "store_when"]))
      end

    names |> Enum.uniq() |> Enum.sort()
  end

  # What a Script step's text reads (`Script.Reads`), nil for any other
  # node.
  defp script_analysis(node) when is_map(node) do
    with :step <- Node.type(node),
         "script" <- to_string(get(node, "plugin")),
         %{"source" => source} when is_binary(source) <- get(node, "settings") do
      Reads.analyse(source)
    else
      _other -> nil
    end
  end

  defp script_reads(nil), do: []
  defp script_reads(%{fields: fields}), do: for("context." <> name <- fields, do: name)

  defp settings_reads(%{"in" => "context", "name" => name} = location) when is_binary(name),
    do: [String.trim(name) | settings_reads(Map.drop(location, ["in", "name"]))]

  defp settings_reads(%{"type" => "context", "name" => name} = condition) when is_binary(name),
    do: [String.trim(name) | settings_reads(Map.drop(condition, ["type", "name"]))]

  defp settings_reads(%{} = map) when not is_struct(map) do
    Enum.flat_map(map, fn
      # A write, not a read.
      {key, %{"in" => "context"}} when key in ["to", "target"] -> []
      {_key, value} -> settings_reads(value)
    end)
  end

  defp settings_reads(list) when is_list(list), do: Enum.flat_map(list, &settings_reads/1)

  defp settings_reads(text) when is_binary(text) do
    if String.contains?(text, "${context."),
      do: @template |> Regex.scan(text, capture: :all_but_first) |> Enum.map(&hd/1),
      else: []
  end

  defp settings_reads(_other), do: []

  defp without_steps(list) when is_list(list),
    do: Enum.map(list, &if(is_map(&1), do: Map.drop(&1, ["steps", :steps]), else: &1))

  defp without_steps(_other), do: []

  # A stored node has string keys, a node built in code atom keys.
  defp get(node, "plugin"), do: Map.get(node, "plugin") || Map.get(node, :plugin)
  defp get(node, "settings"), do: Map.get(node, "settings") || Map.get(node, :settings)
  defp get(node, "branches"), do: Map.get(node, "branches") || Map.get(node, :branches)
  defp get(node, "catches"), do: Map.get(node, "catches") || Map.get(node, :catches)
end
