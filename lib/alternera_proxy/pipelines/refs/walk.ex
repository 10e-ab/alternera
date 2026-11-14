defmodule AlterneraProxy.Pipelines.Refs.Walk do
  @moduledoc """
  The walks the reference finders share (`Pipelines.Refs`), each carrying
  the path from the root of what it walks: map keys as they are stored
  (strings, or atoms in a node built in code) and list positions.

    * `nodes/2`, `list_nodes/4`: every node of a pipeline's lists, with its
      section, its `Pipelines.Node` path and its key path, in the order of
      `Node.walk/4`.
    * `values/2`: every map and text in any term, depth first, each map
      before what it holds.
    * `steps/1`: the plugin steps among `values/2`, where the finder reads
      a step's own text through its plugin (`Pipelines.StepAnalysis`).
    * `index/1` and `place/2`: which node a path leads into.
    * `fetch/2` and `update/3`: the value at a path, and a term with the
      value at a path replaced.
  """

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node

  @typedoc "A node of a pipeline's lists, as `nodes/2` lists it."
  @type entry :: %{
          section: atom(),
          node: map(),
          path: Node.path(),
          at: [term()],
          label: String.t()
        }

  @doc """
  Every node of `lists` (a pipeline's lists, stored or built in code), in
  the order of `Node.walk/4`. `inline: false` leaves out what an inline For
  each holds (`Node.without_inline/1`).
  """
  @spec nodes(map(), keyword()) :: [entry()]
  def nodes(lists, opts \\ []) when is_map(lists) do
    Enum.flat_map(Flow.keys(), fn section ->
      case section_key(lists, section) do
        nil -> []
        key -> list_nodes(Map.fetch!(lists, key), section, [key], opts)
      end
    end)
  end

  @doc "As `nodes/2` for one list of nodes under `section`, its key path `at`."
  @spec list_nodes(term(), atom() | String.t(), [term()], keyword()) :: [entry()]
  def list_nodes(nodes, section, at, opts \\ []) do
    inline? = Keyword.get(opts, :inline, true)

    nodes
    |> walk_list(section, to_string(section), nil, Enum.reverse(at), inline?, [])
    |> Enum.reverse()
  end

  @doc "The key `lists` holds `section` under (an atom or its string), or nil."
  @spec section_key(map(), atom()) :: atom() | String.t() | nil
  def section_key(lists, section) do
    cond do
      is_list(Map.get(lists, section)) -> section
      is_list(Map.get(lists, Atom.to_string(section))) -> Atom.to_string(section)
      true -> nil
    end
  end

  defp walk_list(nodes, section, parent, segment, at, inline?, acc) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {%_{}, _index}, acc ->
        acc

      {node, index}, acc when is_map(node) ->
        path = Node.child_path(parent, segment, index)
        node_at = [index | at]

        entry = %{
          section: section_atom(section),
          node: node,
          path: path,
          at: Enum.reverse(node_at),
          label: Node.id(node) || path
        }

        node
        |> children(inline?)
        |> Enum.reduce([entry | acc], fn {child_segment, keys, list}, acc ->
          walk_list(list, section, path, child_segment, Enum.reverse(keys, node_at), inline?, acc)
        end)

      _other, acc ->
        acc
    end)
  end

  defp walk_list(_other, _section, _parent, _segment, _at, _inline?, acc), do: acc

  defp section_atom(section) when is_atom(section), do: section
  defp section_atom(section), do: Enum.find(Flow.keys(), &(Atom.to_string(&1) == section))

  # The lists a node holds, as `Node.children/1` names them, each with the
  # keys that lead to it from the node.
  defp children(node, inline?) do
    case Node.type(node) do
      :step ->
        if inline? and Node.inline_scope?(node),
          do: [own_list(node, :steps, Node.inline_segment(node))],
          else: []

      :choice ->
        branches =
          with_key(node, :branches, fn key, branches ->
            branches
            |> Enum.with_index()
            |> Enum.flat_map(fn {branch, index} ->
              with_key(branch, :steps, fn steps_key, steps ->
                [{"branch:#{index}", [key, index, steps_key], steps}]
              end)
            end)
          end)

        branches ++ with_key(node, :otherwise, &[{"otherwise", [&1], &2}])

      :try ->
        catches =
          with_key(node, :catches, fn key, catches ->
            catches
            |> Enum.with_index()
            |> Enum.flat_map(fn {handler, index} ->
              with_key(handler, :steps, fn steps_key, steps ->
                [{"catch:#{index}", [key, index, steps_key], steps}]
              end)
            end)
          end)

        with_key(node, :steps, &[{"try", [&1], &2}]) ++ catches

      type ->
        with_key(node, :steps, &[{Atom.to_string(type), [&1], &2}])
    end
  end

  defp own_list(node, key, segment) do
    [child] = with_key(node, key, &[{segment, [&1], &2}])
    child
  end

  # `fun.(key, list)` for the list `map` holds under `key` or its string.
  defp with_key(map, key, fun) when is_map(map) do
    string = Atom.to_string(key)

    cond do
      is_list(Map.get(map, string)) -> fun.(string, Map.fetch!(map, string))
      is_list(Map.get(map, key)) -> fun.(key, Map.fetch!(map, key))
      true -> []
    end
  end

  defp with_key(_other, _key, _fun), do: []

  @doc """
  Every map (no struct) and text in `term` and below, depth first, each map
  before what it holds, as `{path, value}`; `base` is put in front of every
  path.
  """
  @spec values(term(), [term()]) :: [{[term()], map() | String.t()}]
  def values(term, base \\ []), do: term |> collect(Enum.reverse(base), []) |> Enum.reverse()

  defp collect(%_{}, _at, acc), do: acc

  defp collect(%{} = map, at, acc) do
    Enum.reduce(map, [{Enum.reverse(at), map} | acc], fn {key, value}, acc ->
      collect(value, [key | at], acc)
    end)
  end

  defp collect(list, at, acc) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {value, index}, acc -> collect(value, [index | at], acc) end)
  end

  defp collect(text, at, acc) when is_binary(text), do: [{Enum.reverse(at), text} | acc]
  defp collect(_other, _at, acc), do: acc

  @doc """
  The plugin steps of `term` and below (a map with a plugin and its
  settings, stored or built in code), as `{path, step}`.
  """
  @spec steps(term()) :: [{[term()], map()}]
  def steps(term) do
    for {path, %{} = map} <- values(term), step?(map), do: {path, map}
  end

  @doc "Whether `map` is a plugin step with its settings."
  @spec step?(term()) :: boolean()
  def step?(map) when is_map(map) do
    is_binary(Node.step_kind(map)) and
      is_map(Map.get(map, "settings", Map.get(map, :settings)))
  end

  def step?(_other), do: false

  @doc "The key `step` holds its settings under."
  @spec settings_key(map()) :: String.t() | atom()
  def settings_key(step), do: if(Map.has_key?(step, "settings"), do: "settings", else: :settings)

  @doc "A step's settings, `%{}` without any."
  @spec fetch_settings(map()) :: map()
  def fetch_settings(step) do
    case field(step, "settings") do
      %{} = settings -> settings
      _none -> %{}
    end
  end

  @doc """
  A step's id: a stored step's `"id"`, or the editor's node's `step_id`;
  nil without one.
  """
  @spec step_id(map()) :: String.t() | nil
  def step_id(step) do
    case field(step, "id") || Map.get(step, :step_id) do
      id when is_binary(id) and id != "" -> String.trim(id)
      _none -> nil
    end
  end

  @doc "The value under `key` in `map`, as a string or an atom key."
  @spec field(term(), String.t()) :: term()
  # A step's kind (`Node.step_kind/1`): its plugin, or its type for a step
  # of the language's own; an around container names a plugin but is none.
  def field(%{} = map, "plugin"), do: Node.step_kind(map)

  def field(%{} = map, key) do
    case map do
      %{^key => value} -> value
      _other -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  def field(_other, _key), do: nil

  @doc "The key `map` holds `key` under: the string, or its atom when only that is there."
  @spec key_in(map(), String.t()) :: String.t() | atom()
  def key_in(map, key) do
    if not Map.has_key?(map, key) and Map.has_key?(map, String.to_existing_atom(key)),
      do: String.to_existing_atom(key),
      else: key
  end

  @doc """
  The nodes of `term` by their key path, when `term` is a pipeline's
  lists; an empty index for any other term.
  """
  @spec index(term()) :: %{[term()] => entry()}
  def index(term) when is_map(term) and not is_struct(term),
    do: term |> nodes() |> Map.new(&{&1.at, &1})

  def index(_term), do: %{}

  @doc "The node `path` leads into, of `index/1`'s: the deepest node on it, or nil."
  @spec place(%{[term()] => entry()}, [term()]) :: entry() | nil
  def place(index, _path) when map_size(index) == 0, do: nil

  def place(index, path) do
    path
    |> prefixes()
    |> Enum.find_value(&Map.get(index, &1))
  end

  # The path's prefixes, longest first.
  defp prefixes(path) do
    path
    |> Enum.reverse()
    |> Stream.unfold(fn
      [] -> nil
      [_last | rest] = reversed -> {Enum.reverse(reversed), rest}
    end)
  end

  @doc "The value at `path` in `term`: `{:ok, value}` or `:error`."
  @spec fetch(term(), [term()]) :: {:ok, term()} | :error
  def fetch(term, []), do: {:ok, term}

  def fetch(%{} = map, [key | rest]) when not is_struct(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> fetch(value, rest)
      :error -> :error
    end
  end

  def fetch(list, [index | rest]) when is_list(list) and is_integer(index) do
    case Enum.fetch(list, index) do
      {:ok, value} -> fetch(value, rest)
      :error -> :error
    end
  end

  def fetch(_other, _path), do: :error

  @doc "`term` with the value at `path` replaced by `fun.(value)`; unchanged where the path leads nowhere."
  @spec update(term(), [term()], (term() -> term())) :: term()
  def update(term, [], fun), do: fun.(term)

  def update(%{} = map, [key | rest], fun) when not is_struct(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> Map.put(map, key, update(value, rest, fun))
      :error -> map
    end
  end

  def update(list, [index | rest], fun) when is_list(list) and is_integer(index) do
    if index < length(list),
      do: List.update_at(list, index, &update(&1, rest, fun)),
      else: list
  end

  def update(other, _path, _fun), do: other
end
