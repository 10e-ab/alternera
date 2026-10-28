defmodule AlterneraProxy.Pipelines.StepOutputs do
  @moduledoc """
  The values a step leaves in the exchange under its id, for later steps
  of the same pipeline to read (spec 056 S2): a Request's `body`, `status`
  and `headers`, a Script's returned `body` and its named `outputs`, a
  Transform's or a Map's `body`, a Validate's `valid` and `errors`, a pivot's
  returned `status` and `headers`.

  The exchange holds them as `ex.steps`, a map of scope to step id to
  values (`t:values/0`, output name to value). The scope is
  `{pipeline_id, call_scope}` (`scope_key/2`): a pipeline's own steps read
  their outputs, never another pipeline's, and a called pipeline's steps
  read theirs apart from their caller's. Variables remain the way to share
  a value between pipelines.

  A later step reads one by a location (`{"in": "steps", "id": …,
  "output": …}`, `Plugins.Location`), a template (`${steps.<id>.<output>}`,
  `template_refs/1`), a `step` condition (`Pipelines.Matcher`) or a
  script's `steps` table (`Plugins.Script.Lua`). `fetch/3` is the one read
  all of them share: an output's value, then a key or a JSON path inside
  it. The first segment below `headers` is a header name, matched in any
  case (the values are stored with lower-case names); below any other
  output the segments walk the value, text read as JSON first
  (`JsonPath.dig/2`).

  The runner keeps a step's `body` and `outputs` only when a later step
  reads them (`Runner.prepare/2` collects the references, `refs/1`); its
  other outputs always, since they are small. Each value is held up to the
  variable cap (`Plugins.Location`'s `var_bytes`): past it the step fails
  with `step_output_too_large` (`check_size/3`).
  """

  alias AlterneraProxy.Plugins.JsonPath

  @typedoc "One step's outputs: output name to value."
  @type values :: %{String.t() => term()}

  @typedoc "A scope's outputs: step id to values."
  @type scope :: %{String.t() => values()}

  @typedoc "Whose outputs: the pipeline and the call it runs in."
  @type scope_key :: {String.t() | nil, String.t()}

  @typedoc """
  What a pipeline's steps read of each other: step id to the outputs read
  (`:all` when a reader cannot be followed, a script reaching `steps` by a
  computed name), and `:all` for the whole map when such a reader may reach
  any step.
  """
  @type refs :: %{String.t() => :all | MapSet.t(String.t())} | :all

  # The outputs kept only when a later step reads them: they may be large.
  @read_only_when_referenced ["body", "outputs"]

  # `${steps.<id>.<output>}` and `${steps.<id>.<output>.<key-or-path>}`.
  @template ~r/\$\{steps\.([a-z0-9][a-z0-9-]*)\.([A-Za-z_][A-Za-z0-9_]*)(?:\.([^}]*))?\}/

  @doc "The key of the outputs of `pipeline_id`'s steps in `call_scope`."
  @spec scope_key(String.t() | nil, String.t()) :: scope_key()
  def scope_key(pipeline_id, call_scope), do: {pipeline_id, call_scope}

  @doc "The template that reads a step output, for `Proxy.HttpUtils`."
  @spec template() :: Regex.t()
  def template, do: @template

  @doc """
  The value of step `id`'s `output`, at `segments` inside it (see the
  module doc): `{:ok, value}`, or `:error` when the step did not run, kept
  no such output, or the segments lead nowhere.
  """
  @spec fetch(scope() | nil, {String.t(), String.t()}, [String.t()]) :: {:ok, term()} | :error
  def fetch(scope, {id, output}, segments) when is_map(scope) do
    with {:ok, values} when is_map(values) <- Map.fetch(scope, id),
         {:ok, value} <- Map.fetch(values, output) do
      dig(output, value, segments)
    else
      _missing -> :error
    end
  end

  def fetch(_scope, _ref, _segments), do: :error

  defp dig(_output, value, []), do: {:ok, value}

  defp dig("headers", %{} = headers, [name | rest]) do
    name = String.downcase(name)

    case Enum.find(headers, fn {key, _value} -> String.downcase(to_string(key)) == name end) do
      {_key, value} -> JsonPath.dig(value, rest)
      nil -> :error
    end
  end

  defp dig(_output, value, segments), do: JsonPath.dig(value, segments)

  @doc """
  The values a step keeps of what it returned (`extras.values`): its
  `body` and `outputs` only when `kept` names them (`:all`, or the output
  names a later step reads), the rest always.
  """
  @spec kept(values() | nil, :all | [String.t()] | nil) :: values()
  def kept(nil, _kept), do: %{}

  def kept(values, :all) when is_map(values), do: values

  def kept(values, kept) when is_map(values) do
    read = kept || []

    Map.filter(values, fn {name, _value} ->
      name not in @read_only_when_referenced or name in read
    end)
  end

  @doc """
  `:ok` when every value holds at most `max_bytes` (as JSON; text, and a
  body handle the runner has not read, by its bytes), else
  `{:error, message}` naming the step and the output.
  """
  @spec check_size(values(), String.t(), pos_integer()) :: :ok | {:error, String.t()}
  def check_size(values, step_id, max_bytes) do
    Enum.find_value(values, :ok, fn {name, value} ->
      bytes = size(value)

      if bytes > max_bytes,
        do:
          {:error,
           "output #{name} of step #{step_id} would hold #{bytes} bytes, over #{max_bytes}"}
    end)
  end

  defp size(value) when is_binary(value), do: byte_size(value)
  # A body the runner holds as a handle (`Pipelines.Body`), by its length.
  defp size({:inline, body}) when is_binary(body), do: byte_size(body)
  defp size({:file, _path, bytes}) when is_integer(bytes), do: bytes

  defp size(value) do
    case Jason.encode(value) do
      {:ok, json} -> byte_size(json)
      {:error, _reason} -> value |> :erlang.term_to_binary() |> byte_size()
    end
  end

  @doc "The `{id, output}` pairs the `${steps.…}` templates in `text` read."
  @spec template_refs(String.t()) :: [{String.t(), String.t()}]
  def template_refs(text) when is_binary(text) do
    if String.contains?(text, "${steps.") do
      Regex.scan(@template, text, capture: :all_but_first)
      |> Enum.map(fn [id, output | _rest] -> {id, output} end)
    else
      []
    end
  end

  def template_refs(_text), do: []

  @doc """
  The step outputs a stored step reads in its `settings` and a container's
  conditions: `{"in": "steps"}` locations at any depth, `${steps.…}`
  templates in any string, `step` conditions. A Script's source is read by
  `Script.Reads` (`script_refs/1`), not here.
  """
  @spec settings_refs(term()) :: [{String.t(), String.t()}]
  def settings_refs(%{"in" => "steps", "id" => id, "output" => output} = location)
      when is_binary(id) and is_binary(output),
      do: [{id, output} | location |> Map.drop(["in", "id", "output"]) |> settings_refs()]

  def settings_refs(%{"type" => "step", "id" => id, "output" => output} = condition)
      when is_binary(id) and is_binary(output),
      do: [{id, output} | condition |> Map.drop(["type", "id", "output"]) |> settings_refs()]

  def settings_refs(%{} = map) when not is_struct(map),
    do: Enum.flat_map(map, fn {_key, value} -> settings_refs(value) end)

  def settings_refs(list) when is_list(list), do: Enum.flat_map(list, &settings_refs/1)
  def settings_refs(text) when is_binary(text), do: template_refs(text)
  def settings_refs(_other), do: []

  @doc """
  The step outputs a script reads, from its `Script.Reads` analysis:
  `{:ok, pairs}` (an output of `nil` is any output of that step), or
  `:unknown` when it may reach any step.
  """
  @spec script_refs(map() | nil) :: {:ok, [{String.t(), String.t() | nil}]} | :unknown
  def script_refs(%{steps_unknown: true}), do: :unknown

  def script_refs(%{fields: fields}) when is_list(fields) do
    {:ok,
     Enum.flat_map(fields, fn
       "steps." <> rest ->
         case String.split(rest, ".", parts: 2) do
           [id, output] -> [{id, output}]
           [id] -> [{id, nil}]
         end

       _other ->
         []
     end)}
  end

  def script_refs(_reads), do: {:ok, []}

  @doc """
  The references as `t:refs/0`: `pairs` of `{id, output}` (`nil` for any
  output), or `:all` among them for a reader that may reach any step.
  """
  @spec refs([{String.t(), String.t() | nil}] | :all) :: refs()
  def refs(pairs) do
    if Enum.member?(pairs, :all) do
      :all
    else
      Enum.reduce(pairs, %{}, fn
        {id, nil}, acc ->
          Map.put(acc, id, :all)

        {id, output}, acc ->
          Map.update(acc, id, MapSet.new([output]), fn
            :all -> :all
            set -> MapSet.put(set, output)
          end)
      end)
    end
  end

  @doc """
  What of step `id`'s outputs is read (`refs/1`), for `kept/2`: `:all`,
  the output names sorted, or nil for none. Plain data: a prepared step
  carries it, and a compile embeds it.
  """
  @spec read_of(refs(), String.t() | nil) :: :all | [String.t()] | nil
  def read_of(:all, _id), do: :all
  def read_of(_refs, nil), do: nil

  def read_of(refs, id) when is_map(refs) do
    case Map.get(refs, id) do
      %MapSet{} = names -> names |> MapSet.to_list() |> Enum.sort()
      other -> other
    end
  end

  @doc "Whether `read_of/2`'s answer reads `output`."
  @spec reads?(:all | [String.t()] | nil, String.t()) :: boolean()
  def reads?(:all, _output), do: true
  def reads?(names, output) when is_list(names), do: output in names
  def reads?(nil, _output), do: false
end
