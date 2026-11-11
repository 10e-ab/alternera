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
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis

  @typedoc """
  What one node does with context itself: the names it reads and writes,
  sorted, and `whole?` when a Script uses the `context` table as a whole.
  """
  @type context_use :: %{reads: [String.t()], writes: [String.t()], whole?: boolean()}

  @template ~r/\$\{context\.([A-Za-z_][A-Za-z0-9_]{0,63})(?:\.([^}]*))?\}/

  @doc "The context names `lists` (a pipeline's sections) read, sorted."
  @spec reads(map()) :: [String.t()]
  def reads(lists) when is_map(lists) do
    for(%Ref{role: :read, name: name} <- sites(lists), is_binary(name), uniq: true, do: name)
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
    |> Walk.list_nodes(section, [section])
    |> Enum.map(fn entry -> {entry.label, entry.node |> read_sites(entry.at) |> names()} end)
    |> Enum.reject(fn {_node, names} -> names == [] end)
  end

  def node_reads(_other, _section), do: []

  @doc """
  Every place `lists` (a pipeline's sections) read or write a context
  value (`Pipelines.Refs.Ref`, kind `:context`): a node's own reads (a
  `:location`, a `context` `:condition`, a `:template`, a script's `:lua`
  read, which names nothing and is uncertain when the script reads the
  whole `context`), then the writes (`Nesting.place_sites/4`).
  """
  @spec sites(map()) :: [Ref.t()]
  def sites(lists) when is_map(lists) do
    reads =
      for entry <- Walk.nodes(lists),
          ref <- read_sites(entry.node, entry.at),
          do: %{ref | section: entry.section, node: entry.label}

    writes =
      for section <- Flow.keys(),
          key = Walk.section_key(lists, section),
          key != nil,
          site <- Nesting.place_sites(Map.fetch!(lists, key), section, "context", [key]),
          do: %Ref{
            kind: :context,
            name: site.name,
            section: section,
            node: site.node,
            path: site.at,
            form: :location,
            role: :write
          }

    reads ++ writes
  end

  @doc "The context names the `${context.…}` templates in `text` read, in order."
  @spec text_names(String.t()) :: [String.t()]
  def text_names(text) when is_binary(text) do
    if String.contains?(text, "${context."),
      do: @template |> Regex.scan(text, capture: :all_but_first) |> Enum.map(&hd/1),
      else: []
  end

  @doc """
  What `node` does with context itself, the steps inside a container left
  to their own calls: what the flow's nodes show (`FlowGraph`). A name
  still blank in a draft is left out.
  """
  @spec node_use(map()) :: context_use()
  def node_use(node) when is_map(node) do
    analysis = script_analysis(node)

    %{
      reads: node |> read_sites([], analysis) |> names() |> List.delete(""),
      writes: node |> Nesting.own_writes("context") |> List.delete(""),
      whole?: analysis != nil and "context" in analysis.fields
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

  defp names(sites),
    do: for(%Ref{name: name} <- sites, is_binary(name), uniq: true, do: name) |> Enum.sort()

  # The places `node`, at key path `at`, reads context itself: a step's
  # settings and text, a container's own conditions (not what it holds).
  defp read_sites(node, at, analysis \\ :ask)

  defp read_sites(node, at, :ask) when is_map(node),
    do: read_sites(node, at, script_analysis(node))

  defp read_sites(node, at, analysis) when is_map(node) do
    sites =
      case Node.type(node) do
        :step ->
          own_sites(node, ["settings", :settings], at) ++ script_sites(node, at, analysis)

        :choice ->
          parts_sites(node, ["branches", :branches], at)

        :try ->
          parts_sites(node, ["catches", :catches], at)

        :cache ->
          settings = Node.settings(node)

          for key <- ["key", "skip_lookup_when", "store_when"],
              Map.has_key?(settings, key),
              site <- value_sites(Map.fetch!(settings, key), at ++ ["settings", key]),
              do: site

        guard when guard in [:throttle, :circuit_breaker, :around] ->
          []
      end

    Enum.map(sites, fn {name, form, path} ->
      %Ref{kind: :context, name: name, path: path, form: form, role: :read}
    end) ++ whole_context(node, at, analysis)
  end

  defp own_sites(node, keys, at) do
    case Enum.find(keys, &Map.has_key?(node, &1)) do
      nil -> []
      key -> value_sites(Map.fetch!(node, key), at ++ [key])
    end
  end

  # A choice's branches or a try's catches, without the steps they hold.
  defp parts_sites(node, keys, at) do
    case Enum.find(keys, &is_list(Map.get(node, &1))) do
      nil ->
        []

      key ->
        node
        |> Map.fetch!(key)
        |> Enum.with_index()
        |> Enum.flat_map(fn
          {%{} = part, index} ->
            value_sites(Map.drop(part, ["steps", :steps]), at ++ [key, index])

          {_other, _index} ->
            []
        end)
    end
  end

  # The reads in a stored value: `context` locations anywhere but a To
  # row's `to` or a step's `target` (a write), `context` conditions and
  # templates.
  defp value_sites(value, base) do
    for {path, item} <- Walk.values(value, base), site <- match(path, item), do: site
  end

  defp match(path, %{"in" => "context", "name" => name}) when is_binary(name),
    do:
      if(List.last(path) in ["to", "target"],
        do: [],
        else: [{String.trim(name), :location, path}]
      )

  defp match(path, %{"type" => "context", "name" => name}) when is_binary(name),
    do: [{String.trim(name), :condition, path}]

  defp match(path, text) when is_binary(text),
    do: for(name <- text_names(text), do: {name, :template, path})

  defp match(_path, _map), do: []

  # What a Script step's text reads (`Script.Reads`), nil for any other
  # node.
  defp script_analysis(node) when is_map(node) do
    if Node.type(node) == :step, do: StepAnalysis.reads(node)
  end

  defp script_sites(_node, _at, nil), do: []

  defp script_sites(node, at, %{fields: fields}) do
    path = at ++ [Walk.settings_key(node)]
    for "context." <> name <- fields, do: {name, :lua, path}
  end

  # A script that reads the `context` table as a whole may read any name.
  defp whole_context(node, at, %{fields: fields}) do
    if "context" in fields,
      do: [
        %Ref{
          kind: :context,
          path: at ++ [Walk.settings_key(node)],
          form: :lua,
          role: :read,
          certainty: {:uncertain, "the script reads the whole context"}
        }
      ],
      else: []
  end

  defp whole_context(_node, _at, _analysis), do: []
end
