defmodule AlterneraProxy.Pipelines.CallInputs do
  @moduledoc """
  The inputs a Call step passes to the pipeline it runs (spec 056 S4,
  FR-060 to FR-061), and where a called pipeline reads them.

  A Call step stores them as a list, each named, with a `value` template
  or a `from` location resolved in the caller before the callee runs:

      [%{"name" => "item_number", "value" => "${path.id}"},
       %{"name" => "who", "from" => %{"in" => "request_headers", "name" => "X-User"}}]

  A row may carry `"omit_empty": true` ("leave out when empty", spec 059
  FR-010): a value that resolves or reads as `""` is then not passed, so a
  callee's default applies. Without it an empty text is a value. A `from`
  location that reads nothing is always left out.

  The callee reads them as the `input` location (`Plugin.Location`), as
  `${input.<name>}` in a template (`HttpUtils`), as the `input`
  condition (`Pipelines.Matcher`) and as Lua's `input` table
  (`Plugins.Script`). An input not passed reads as missing. A callee does
  not see its caller's inputs, and the caller's are there again after the
  call (`Pipelines.Runner`).

  Parsing, resolving and bounding a step's inputs is the SDK's
  (`Plugin.Provisional.Inputs`), so a plugin from another project passes
  inputs the same way; this module delegates to it. What stays here reads
  pipelines: `refs/1` finds the names a pipeline reads, for the Call
  editor's fields and the save warning for an input no caller passes.
  """

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Plugin.Input
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.Inputs

  @template ~r/\$\{input\.([A-Za-z_][A-Za-z0-9_]{0,63})(?:\.([^}]*))?\}/
  @reserved_for_each ~w(item index)
  # The input the runner reads a For each step's `each` through (`resolve/2`).
  @each_input "_each"

  @typedoc "A parsed input (`Plugin.Provisional.Inputs.input/0`)."
  @type input :: Inputs.input()

  @doc "Whether `name` is a valid input name (`Plugin.Input.name?/1`)."
  @spec name?(term()) :: boolean()
  defdelegate name?(name), to: Input

  @doc "The template that reads an input, for `HttpUtils`."
  @spec template() :: Regex.t()
  def template, do: @template

  @doc "Parses a step's stored `inputs` (`Plugin.Provisional.Inputs.parse/2`)."
  @spec parse(term(), :request | :response | :answer) :: {:ok, [input()]} | {:error, String.t()}
  defdelegate parse(inputs, direction), to: Inputs

  @doc "A stored value as its text (`Plugin.Provisional.Inputs.value_text/1`)."
  @spec value_text(term()) :: {:ok, String.t()} | :error
  defdelegate value_text(value), to: Inputs

  @doc "The value templates of stored `inputs` (`Plugin.Provisional.Inputs.exchange_templates/1`)."
  @spec exchange_templates(term()) :: [{String.t(), String.t()}]
  defdelegate exchange_templates(inputs), to: Inputs

  @doc """
  The texts of stored `inputs` that take the tenant's variables, each of
  `kind`, for the `templates/1` of a step that passes inputs: every value
  written as text. Without them the runner would not load the tenant's
  variables for the step (`Runner.Prepare`'s `tenant_vars?`), and a
  `{{NAME}}` in an input would fail as undefined.
  """
  @spec var_templates(term(), :plain | :secret) :: [{String.t(), :plain | :secret}]
  def var_templates(inputs, kind) when kind in [:plain, :secret],
    do: for({_label, text} <- exchange_templates(inputs), do: {text, kind})

  @doc "The inputs resolved against `view` (`Plugin.Provisional.Inputs.resolve/2`)."
  @spec resolve([input()], Location.view()) :: {:ok, map()} | {:error, String.t()}
  defdelegate resolve(inputs, view), to: Inputs

  @doc "Whether every input fits `max_bytes` (`Plugin.Provisional.Inputs.check_size/2`)."
  @spec check_size(map(), pos_integer()) :: :ok | {:error, String.t()}
  defdelegate check_size(inputs, max_bytes), to: Inputs

  @doc "The inputs with their body handles read (`Plugin.Provisional.Inputs.read_bodies/1`)."
  @spec read_bodies(map()) :: {:ok, map()} | {:error, String.t()}
  defdelegate read_bodies(inputs), to: Inputs

  @doc """
  An input's value at `segments` inside it, as a variable is read:
  `{:ok, value}` or `:error` when it was not passed or the path leads
  nowhere.
  """
  @spec fetch(map() | nil, String.t(), JsonPath.segments()) :: {:ok, term()} | :error
  defdelegate fetch(inputs, name, segments), to: Input

  @doc "The inputs every iteration of a For each step gets: the element and its position."
  @spec reserved_for_each() :: [String.t()]
  def reserved_for_each, do: @reserved_for_each

  @doc "The name a For each step's `each` is resolved under, among its `inputs`."
  @spec each_input() :: String.t()
  def each_input, do: @each_input

  @doc """
  The input names a pipeline's stored lists read, sorted: `input`
  locations, `${input.<name>}` templates and `input` conditions at any
  depth, and a Script's `input.<name>` (`Script.Reads`).
  """
  @spec refs(map()) :: [String.t()]
  def refs(lists) when is_map(lists) do
    for(%Ref{name: name} <- sites(lists), uniq: true, do: name) |> Enum.sort()
  end

  @doc """
  Every place `lists` (a pipeline's sections) read an input
  (`Pipelines.Refs.Ref`, kind `:input`): `input` `:location`s, `:condition`s
  and `:template`s in any of the nodes' values, and a script's `:lua` reads
  (`path` its settings). What an inline For each's steps read is that
  loop's, not the pipeline's, and is left out. What `refs/1` names.
  """
  @spec sites(map()) :: [Ref.t()]
  def sites(lists) when is_map(lists) do
    Enum.flat_map(Flow.keys(), fn section ->
      case Walk.section_key(lists, section) do
        nil -> []
        key -> list_sites(Node.without_inline(Map.fetch!(lists, key)), section, [key])
      end
    end)
  end

  defp list_sites(nodes, section, base) do
    entries = Walk.list_nodes(nodes, section, base)
    index = Map.new(entries, &{&1.at, &1})

    values =
      for {path, value} <- Walk.values(nodes, base),
          {name, form} <- match(path, value),
          do: Refs.place(input_ref(name, form, path), index)

    scripts =
      for %{node: node} = entry <- entries,
          Node.type(node) == :step,
          {name, path} <- script_sites(node, entry.at),
          do: %{input_ref(name, :lua, path) | section: entry.section, node: entry.label}

    values ++ scripts
  end

  defp input_ref(name, form, path),
    do: %Ref{kind: :input, name: name, path: path, form: form, role: :read}

  @doc "The input names the `${input.…}` templates in `text` read, in order."
  @spec text_names(String.t()) :: [String.t()]
  def text_names(text) when is_binary(text) do
    if String.contains?(text, "${input."),
      do: Regex.scan(@template, text, capture: :all_but_first) |> Enum.map(&hd/1),
      else: []
  end

  @doc """
  The input names each node of `nodes` reads itself (a step's settings and
  a Script's source; a container's branch and catch conditions, not what
  it holds), as `{node, names}` for the nodes that read any, depth
  first: what a save refusal names (spec 059 FR-004). `node` is the node's
  id, or its path under `section` (`before/2`) when it has none.
  """
  @spec node_refs([map()], atom() | String.t()) :: [{String.t(), [String.t()]}]
  def node_refs(nodes, section) when is_list(nodes) do
    nodes
    |> Node.without_inline()
    |> Node.walk(section, fn node, path -> {Node.id(node) || path, own_refs(node)} end)
    |> Enum.reject(fn {_node, names} -> names == [] end)
  end

  def node_refs(_other, _section), do: []

  @doc """
  As `node_refs/2`, with each node's path under `section`:
  `{node, path, names}`, so a check can tell where a node stands (a
  catch of a Try is `…/catch:<n>/…`).
  """
  @spec node_refs_at([map()], atom() | String.t()) :: [{String.t(), String.t(), [String.t()]}]
  def node_refs_at(nodes, section) when is_list(nodes) do
    nodes
    |> Node.without_inline()
    |> Node.walk(section, fn node, path -> {Node.id(node) || path, path, own_refs(node)} end)
    |> Enum.reject(fn {_node, _path, names} -> names == [] end)
  end

  def node_refs_at(_other, _section), do: []

  @doc """
  Whether a node at `path` under `section` runs once the pipelines inside
  a Continue have answered: After, On error, or a catch of a Try in the
  Implementation (around the Continue). A wrapper reads its wrapper
  parameters only there (spec 059 Q10).
  """
  @spec after_continue?(atom() | String.t(), String.t()) :: boolean()
  def after_continue?(section, path) do
    to_string(section) in ["after", "on_error"] or
      (to_string(section) == "implementation" and String.contains?(path, "/catch:"))
  end

  @doc """
  The input names a pipeline's stored lists read only where
  `after_continue?/2` holds, sorted: on a wrapper, the ones its inner
  pipelines can fill.
  """
  @spec read_after_continue_only(map()) :: [String.t()]
  def read_after_continue_only(lists) when is_map(lists) do
    reads =
      for section <- Flow.keys(),
          {_id, path, names} <- node_refs_at(Flow.get(lists, section), section),
          name <- names,
          do: {name, after_continue?(section, path)}

    reads
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_name, places} -> Enum.all?(places) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp own_refs(node) when is_map(node) do
    parts =
      case Node.type(node) do
        :step ->
          [node_get(node, "settings")]

        :choice ->
          [without_steps(Map.get(node, "branches") || Map.get(node, :branches))]

        :try ->
          [without_steps(Map.get(node, "catches") || Map.get(node, :catches))]

        :cache ->
          [Map.take(Node.settings(node), ["key", "skip_lookup_when", "store_when"])]

        guard when guard in [:throttle, :circuit_breaker, :around] ->
          []
      end

    scripts = if Node.type(node) == :step, do: analysed_refs(node), else: []

    (Enum.flat_map(parts, &settings_refs/1) ++ scripts) |> Enum.uniq() |> Enum.sort()
  end

  defp without_steps(list) when is_list(list),
    do: Enum.map(list, &if(is_map(&1), do: Map.drop(&1, ["steps", :steps]), else: &1))

  defp without_steps(_other), do: []

  defp analysed_refs(step) do
    case StepAnalysis.reads(step) do
      nil -> []
      reads -> script_refs(reads)
    end
  end

  defp script_sites(step, at) do
    path = at ++ [Walk.settings_key(step)]
    for name <- analysed_refs(step), do: {name, path}
  end

  @doc "The input names a Script's `Script.Reads` analysis reads."
  @spec script_refs(map()) :: [String.t()]
  def script_refs(%{fields: fields}) do
    for "input." <> name <- fields, do: name
  end

  @doc "The input names `term` (stored settings, nodes or a string) reads."
  @spec settings_refs(term()) :: [String.t()]
  def settings_refs(term) do
    for {path, value} <- Walk.values(term), {name, _form} <- match(path, value), do: name
  end

  # What the map or text at `path` reads: `{name, form}`.
  defp match(_path, %{"in" => "input", "name" => name}) when is_binary(name),
    do: [{String.trim(name), :location}]

  defp match(_path, %{"type" => "input", "name" => name}) when is_binary(name),
    do: [{String.trim(name), :condition}]

  defp match(_path, text) when is_binary(text),
    do: for(name <- text_names(text), do: {name, :template})

  defp match(_path, _map), do: []

  # A stored node has string keys, a node built in code atom keys: the
  # keys read here and their atoms.
  @node_atoms %{"plugin" => :plugin, "settings" => :settings}

  defp node_get(node, key) do
    case Map.fetch(node, key) do
      {:ok, value} -> value
      :error -> Map.get(node, Map.fetch!(@node_atoms, key))
    end
  end
end
