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

  `refs/1` finds the names a pipeline reads, for the Call editor's fields
  and the save warning for an input no caller passes.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Plugin.Input
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Template

  @template ~r/\$\{input\.([A-Za-z_][A-Za-z0-9_]{0,63})(?:\.([^}]*))?\}/
  @max_inputs 32
  @row_keys ["name", "value", "from", "omit_empty"]
  @reserved_for_each ~w(item index)
  # The input the runner reads a For each step's `each` through (`resolve/2`).
  @each_input "_each"

  @typedoc "A parsed input: its name and a template, or a location to read."
  @type input ::
          %{name: String.t(), value: String.t(), omit_empty: boolean()}
          | %{name: String.t(), from: Location.t(), omit_empty: boolean()}

  @doc "Whether `name` is a valid input name (`Plugin.Input.name?/1`)."
  @spec name?(term()) :: boolean()
  defdelegate name?(name), to: Input

  @doc "The template that reads an input, for `HttpUtils`."
  @spec template() :: Regex.t()
  def template, do: @template

  @doc """
  Parses a Call step's stored `inputs` (nil is none): `{:ok, inputs}` or
  `{:error, message}`. A `from` location must be one a step of `direction`
  may read (`Location.allowed/3`).
  """
  @spec parse(term(), :request | :response | :answer) :: {:ok, [input()]} | {:error, String.t()}
  def parse(nil, _direction), do: {:ok, []}

  def parse(inputs, direction) when is_list(inputs) and length(inputs) <= @max_inputs do
    inputs
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {input, index}, {:ok, acc} ->
      case parse_one(input, direction) do
        {:ok, parsed} ->
          if Enum.any?(acc, &(&1.name == parsed.name)),
            do: {:halt, {:error, "input #{index}: #{parsed.name} is passed twice"}},
            else: {:cont, {:ok, [parsed | acc]}}

        {:error, message} ->
          {:halt, {:error, "input #{index}: #{message}"}}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  def parse(inputs, _direction) when is_list(inputs),
    do: {:error, "a call passes at most #{@max_inputs} inputs"}

  def parse(_other, _direction), do: {:error, "inputs must be a list"}

  defp parse_one(%{} = input, direction) do
    name = input |> Map.get("name") |> trimmed()

    cond do
      not name?(name) ->
        {:error,
         "an input needs a name: a letter or _ first, then letters, digits and _ (at most 64)"}

      Map.keys(input) -- @row_keys != [] ->
        {:error, "unknown key(s) #{Enum.join(Enum.sort(Map.keys(input) -- @row_keys), ", ")}"}

      Map.has_key?(input, "value") and Map.has_key?(input, "from") ->
        {:error, "#{name} takes a value or a from location, not both"}

      not is_boolean(Map.get(input, "omit_empty", false)) ->
        {:error, "omit_empty of #{name} is true or false"}

      is_binary(Map.get(input, "value")) ->
        {:ok, %{name: name, value: Map.get(input, "value"), omit_empty: omit_empty?(input)}}

      Map.has_key?(input, "value") ->
        {:error, "the value of #{name} is text (a template)"}

      Map.has_key?(input, "from") ->
        with {:ok, location} <- Location.parse(Map.get(input, "from")),
             :ok <- Location.allowed(location, direction, :read) do
          {:ok, %{name: name, from: location, omit_empty: omit_empty?(input)}}
        else
          {:error, message} -> {:error, "#{name}: #{message}"}
        end

      true ->
        {:error, "#{name} needs a value or a from location"}
    end
  end

  defp parse_one(_other, _direction), do: {:error, "an input is an object with a name"}

  defp omit_empty?(input), do: Map.get(input, "omit_empty") == true

  defp trimmed(text) when is_binary(text), do: String.trim(text)
  defp trimmed(other), do: other

  @doc """
  The value templates of a Call's or For each's stored `inputs`, labelled
  as a refusal of the row is (`input N`), for the plugin's
  `exchange_templates/1`.
  """
  @spec exchange_templates(term()) :: [{String.t(), String.t()}]
  def exchange_templates(inputs) do
    for {%{"value" => value}, index} <- Enum.with_index(List.wrap(inputs), 1),
        is_binary(value),
        do: {"input #{index}", value}
  end

  @doc """
  The inputs resolved against the caller's `view`: `{:ok, %{name =>
  value}}`, a missing `from` left out, and an empty value left out of a
  row marked `omit_empty`, or `{:error, message}` when a location cannot
  be read. A template that does not resolve raises
  `Plugin.UnresolvedVariableError`, as a step's own templates do.
  """
  @spec resolve([input()], Location.view()) :: {:ok, map()} | {:error, String.t()}
  def resolve(inputs, view) do
    Enum.reduce_while(inputs, {:ok, %{}}, fn
      %{name: name, value: template} = input, {:ok, acc} ->
        {:cont, {:ok, put_input(acc, input, name, Template.resolve(template, view))}}

      %{name: name, from: location} = input, {:ok, acc} ->
        case Location.read(location, view) do
          {:ok, value} -> {:cont, {:ok, put_input(acc, input, name, value)}}
          :missing -> {:cont, {:ok, acc}}
          {:error, reason} -> {:halt, {:error, "input #{name}: #{reason}"}}
        end
    end)
  end

  defp put_input(acc, %{omit_empty: true}, _name, value) when value in ["", {:inline, ""}],
    do: acc

  defp put_input(acc, _input, name, value), do: Map.put(acc, name, value)

  @doc """
  `:ok` when every resolved input holds at most `max_bytes` (a string by
  its bytes, any other value as JSON, as a variable is measured), else
  `{:error, message}` naming the first that holds more: a `from` location
  can read a whole body, which a callee must not get unbounded.
  """
  @spec check_size(map(), pos_integer()) :: :ok | {:error, String.t()}
  def check_size(inputs, max_bytes) do
    Enum.find_value(inputs, :ok, fn {name, value} ->
      bytes = size(value)

      if bytes > max_bytes,
        do: {:error, "input #{name} would hold #{bytes} bytes, over #{max_bytes}"}
    end)
  end

  defp size(value) when is_binary(value), do: byte_size(value)
  # A body a `from` location read as a handle (`Plugin.Body`), by its
  # length: nothing is read to measure it.
  defp size({:inline, body}) when is_binary(body), do: byte_size(body)
  defp size({:file, _path, bytes}) when is_integer(bytes), do: bytes

  defp size(value) do
    case Jason.encode(value) do
      {:ok, json} -> byte_size(json)
      {:error, _reason} -> value |> :erlang.term_to_binary() |> byte_size()
    end
  end

  @doc """
  The inputs with every body handle a `from` location gave read into its
  bytes, for the callee to read as a value: `{:ok, inputs}`, or
  `{:error, message}` when a spooled body cannot be read (logged). Run
  after `check_size/2`, which bounds what is read.
  """
  @spec read_bodies(map()) :: {:ok, map()} | {:error, String.t()}
  def read_bodies(inputs) do
    Enum.reduce_while(inputs, {:ok, %{}}, fn
      {name, {:inline, body}}, {:ok, acc} when is_binary(body) ->
        {:cont, {:ok, Map.put(acc, name, body)}}

      {name, {:file, path, _bytes}}, {:ok, acc} ->
        case File.read(path) do
          {:ok, body} ->
            {:cont, {:ok, Map.put(acc, name, body)}}

          {:error, reason} ->
            Logger.error("Reading input #{name} from #{path} failed: #{inspect(reason)}")
            {:halt, {:error, "input #{name}: the body could not be read"}}
        end

      {name, value}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, name, value)}}
    end)
  end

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
          [Map.take(node, ["key", "skip_lookup_when", "store_when"])]

        guard when guard in [:throttle, :circuit_breaker] ->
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
