defmodule ReactiveProxy.Pipelines.Node do
  @moduledoc """
  The nodes of a pipeline's step tree.

  A section (`on_request`, `on_response`, `on_error`) is a list of nodes.
  A node is a plugin step (`Pipelines.Step`) or a container:

    * `choice` — `"branches"`, each `%{"when" => [condition], "steps" =>
      [node]}`, and an optional `"otherwise"` list;
    * `try` — a body, `"steps"`, and `"catches"`, each `%{"errors" =>
      [type], "when" => [condition], "steps" => [node], "then" =>
      "continue" | "propagate"}`.

  Every node has an `"id"`, unique across the pipeline (all sections, all
  depths), and may be disabled (`"enabled" => false`); a disabled
  container skips everything in it.

  The functions here read both forms a node comes in: stored (string keys,
  `"type" => "choice"`) and prepared by `Pipelines.Runner.prepare/2` (atom
  keys, `type: :choice`). Both are plain data.

  ## Paths

  A node's path names where it sits: the section, then its position in
  each list down to it, with the list named where a container has more
  than one: `branch:<i>` and `otherwise` in a choice, `try` (the body) and
  `catch:<i>` in a try. `"on_request/2/branch:0/1"` is the second node of
  the first branch of the choice at position 2 of On request.
  """

  @type t :: map()
  @type path :: String.t()

  @doc "`:step`, `:choice` or `:try`."
  @spec type(t()) :: :step | :choice | :try
  def type(node) when is_map(node) do
    case Map.get(node, "type", Map.get(node, :type)) do
      type when type in ["choice", :choice] -> :choice
      type when type in ["try", :try] -> :try
      _other -> :step
    end
  end

  @doc "Whether the node is a container (`choice` or `try`)."
  @spec container?(t()) :: boolean()
  def container?(node), do: type(node) != :step

  @doc "The node's id, or nil."
  @spec id(t()) :: String.t() | nil
  def id(node) when is_map(node) do
    case Map.get(node, "id", Map.get(node, :id)) do
      id when is_binary(id) -> id
      _other -> nil
    end
  end

  @doc "Whether the node is disabled (`enabled` is `false`, or a prepared `disabled: true`)."
  @spec disabled?(t()) :: boolean()
  def disabled?(node) when is_map(node) do
    Map.get(node, "enabled", Map.get(node, :enabled)) == false or
      Map.get(node, :disabled) == true
  end

  @doc """
  The lists a container holds, each with the path segment that names it,
  in walk order: a choice's branches then `otherwise`, a try's body then
  its catches. A step holds none.
  """
  @spec children(t()) :: [{String.t(), [t()]}]
  def children(node) do
    case type(node) do
      :step ->
        []

      :choice ->
        branches =
          node
          |> get(:branches)
          |> List.wrap()
          |> Enum.with_index(fn branch, index -> {"branch:#{index}", steps(branch)} end)

        branches ++ [{"otherwise", List.wrap(get(node, :otherwise))}]

      :try ->
        catches =
          node
          |> get(:catches)
          |> List.wrap()
          |> Enum.with_index(fn handler, index -> {"catch:#{index}", steps(handler)} end)

        [{"try", steps(node)} | catches]
    end
  end

  @doc "A path from its section and segments: `path(\"on_request\", [2, \"branch:0\", 1])`."
  @spec path(String.t() | atom(), [String.t() | non_neg_integer()]) :: path()
  def path(section, segments), do: Enum.map_join([section | segments], "/", &to_string/1)

  @doc "The path of the node at `index` of the list at `parent` (a section name or a path)."
  @spec child_path(path() | atom(), String.t() | nil, non_neg_integer()) :: path()
  def child_path(parent, nil, index), do: "#{parent}/#{index}"
  def child_path(parent, segment, index), do: "#{parent}/#{segment}/#{index}"

  @doc """
  Every node of `nodes` and below, depth first, each with its path under
  `section` (a section name, or the path of the list they sit in), as
  `{node, path}`. With `skip_disabled: true`, a disabled container's
  contents are left out (the container itself is listed).
  """
  @spec flatten([t()], path() | atom(), keyword()) :: [{t(), path()}]
  def flatten(nodes, section, opts \\ []) do
    nodes
    |> walk(section, fn node, path -> {node, path} end, opts)
  end

  @doc """
  Calls `fun.(node, path)` on every node of `nodes` and below, depth first
  (a container before what it holds), and returns the results in that
  order. Options as `flatten/3`.
  """
  @spec walk([t()], path() | atom(), (t(), path() -> term()), keyword()) :: [term()]
  def walk(nodes, section, fun, opts \\ []) do
    skip_disabled? = Keyword.get(opts, :skip_disabled, false)

    nodes
    |> do_walk(to_string(section), nil, fun, skip_disabled?, [])
    |> :lists.reverse()
  end

  defp do_walk(nodes, parent, segment, fun, skip_disabled?, acc) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {node, index}, acc ->
      path = child_path(parent, segment, index)
      acc = [fun.(node, path) | acc]

      if is_map(node) and not (skip_disabled? and disabled?(node)) do
        node
        |> children()
        |> Enum.reduce(acc, fn {child_segment, list}, acc ->
          do_walk(list, path, child_segment, fun, skip_disabled?, acc)
        end)
      else
        acc
      end
    end)
  end

  defp do_walk(_other, _parent, _segment, _fun, _skip_disabled?, acc), do: acc

  @doc "The ids of every node of `nodes` and below (nodes without one left out)."
  @spec ids([t()]) :: [String.t()]
  def ids(nodes) do
    nodes
    |> walk("", fn node, _path -> if is_map(node), do: id(node) end)
    |> Enum.reject(&is_nil/1)
  end

  @doc "Every plugin step of `nodes` and below, depth first (containers left out)."
  @spec steps_in([t()], keyword()) :: [t()]
  def steps_in(nodes, opts \\ []) do
    nodes
    |> flatten("", opts)
    |> Enum.flat_map(fn {node, _path} ->
      if is_map(node) and type(node) == :step, do: [node], else: []
    end)
  end

  @doc """
  Rebuilds a tree: `fun` gets each node with its path, after its children
  were rebuilt, and returns the node to keep.
  """
  @spec map_tree([t()], path() | atom(), (t(), path() -> t())) :: [t()]
  def map_tree(nodes, section, fun), do: map_list(nodes, to_string(section), nil, fun)

  defp map_list(nodes, parent, segment, fun) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.map(fn {node, index} ->
      path = child_path(parent, segment, index)
      fun.(map_children(node, path, fun), path)
    end)
  end

  defp map_list(other, _parent, _segment, _fun), do: other

  defp map_children(node, path, fun) when is_map(node) do
    case type(node) do
      :step ->
        node

      :choice ->
        node
        |> update(:branches, fn branches ->
          branches
          |> Enum.with_index()
          |> Enum.map(fn {branch, index} ->
            update(branch, :steps, &map_list(&1, path, "branch:#{index}", fun))
          end)
        end)
        |> update(:otherwise, &map_list(&1, path, "otherwise", fun))

      :try ->
        node
        |> update(:steps, &map_list(&1, path, "try", fun))
        |> update(:catches, fn catches ->
          catches
          |> Enum.with_index()
          |> Enum.map(fn {handler, index} ->
            update(handler, :steps, &map_list(&1, path, "catch:#{index}", fun))
          end)
        end)
    end
  end

  defp map_children(node, _path, _fun), do: node

  # A key of a stored (string) or prepared (atom) node.
  defp get(map, key) when is_map(map), do: Map.get(map, Atom.to_string(key), Map.get(map, key))
  defp get(_other, _key), do: nil

  defp steps(map), do: List.wrap(get(map, :steps))

  defp update(map, key, fun) when is_map(map) do
    string_key = Atom.to_string(key)

    cond do
      Map.has_key?(map, string_key) -> Map.update!(map, string_key, &apply_list(&1, fun))
      Map.has_key?(map, key) -> Map.update!(map, key, &apply_list(&1, fun))
      true -> map
    end
  end

  defp update(other, _key, _fun), do: other

  defp apply_list(list, fun) when is_list(list), do: fun.(list)
  defp apply_list(other, _fun), do: other
end
