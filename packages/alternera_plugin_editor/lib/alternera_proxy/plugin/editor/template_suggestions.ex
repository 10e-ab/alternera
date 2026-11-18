defmodule AlterneraProxy.Plugin.Editor.TemplateSuggestions do
  @moduledoc """
  The `${…}` references a template field suggests (`SuggestInput` in
  `"template"` mode): the references `Plugin.Template` resolves that this
  step is known to have, each with a line saying what it reads.

  `base/1` is what the pipeline knows (`name_hints`, as `LocationPicker`
  takes them): the request facts, the pipeline's path template parameters
  (`:path`, `${path.<name>}`), its own input parameters (`:input`,
  `${input.<name>}`) and the fields a json one's schema declares
  (`:input_fields`, `{"<name>.<field>", type}`, `${input.<name>.<field>}`),
  the variables its steps write (`:vars`,
  `${var.<name>}`) and its declared
  context names (`:context`, `${context.<name>}`), then the fields of
  the signed-in caller (`${caller.<field>}`, `Plugin.Variables`), offered
  everywhere since any pipeline may be reached by a caller who signed in
  (a proxy user at either door, a token at a reverse site) and each reads
  as nothing for one who did not. The fields of the error being handled
  (`${error.<field>}`) come only when `name_hints` has `:error`, which the
  pipeline editor puts there for a step inside a Try's catch or On error,
  where the error is set. `steps/1` adds the outputs of the steps before
  this one (`steps_before`, `%{id, outputs}`), a keyed output's known
  keys each as a reference of its own. Names only, never values.

  `for_step/1` is what a step editor calls: the JSON for its template
  fields from its own `name_hints` and `steps_before`; `for_cache_key/1`
  is the same for a cache's Key, narrowed to what a cache key reads.
  """

  alias AlterneraProxy.Plugin.Editor.HeaderSuggestions
  alias AlterneraProxy.Plugin.Provisional.ResponseCache

  @facts [
    {"method", "The request's method, such as GET"},
    {"path", "The request's path"},
    {"client_ip", "The client's IP address"},
    {"request_id", "The exchange's request id"},
    {"timestamp", "When the request arrived"},
    {"allowed_methods", "The methods the request's path is answered with"}
  ]

  # `${caller.<field>}`: the fields `Plugin.Variables` gives a caller.
  @caller [
    {"key", "The signed-in caller's key: user:<id> or subject:<issuer>:<subject>"},
    {"id", "The signed-in caller's proxy user id"},
    {"name", "The signed-in caller's display name"},
    {"method", "How the caller signed in, such as api_key or jwt"},
    {"subject", "The caller's token subject"},
    {"issuer", "The caller's token issuer"},
    {"groups", "The caller's groups, joined with a comma"},
    {"scopes", "The caller's token scopes, joined with a comma"}
  ]

  # `${error.<field>}`, as `Plugin.Template`'s `error_fields` lists them;
  # `outputs` takes a name after it, so it is not offered bare.
  @error [
    {"type", "The handled error's type, such as upstream_error"},
    {"message", "The handled error's message"},
    {"status", "The status the handled error answers with"},
    {"step_id", "The id of the step that failed"},
    {"target", "What the handled error is about, such as a field"},
    {"attempt", "The attempt the failed step was on"},
    {"answer", "The default answer to the handled error; a path may follow"},
    {"response", "The failed step's response; a path may follow"},
    {"request", "The failed step's request; a path may follow"},
    {"step", "The failed step; a path may follow"},
    {"cause", "The error an On error was handling when it failed itself"}
  ]

  # `value` is what the hook filters on and completes to `${value}`; the
  # label shows the reference as it is written.
  @type entry :: %{value: String.t(), label: String.t(), description: String.t()}

  @doc "The request facts and what `name_hints` names, as suggestion entries."
  @spec base(map() | nil) :: [entry()]
  def base(name_hints) do
    names = fn key -> (name_hints || %{}) |> Map.get(key, []) |> Enum.map(&name/1) end

    Enum.map(@facts, fn {value, description} -> entry(value, description) end) ++
      Enum.map(names.(:input), &entry("input.#{&1}", "Input of this pipeline")) ++
      input_fields(name_hints) ++
      Enum.map(names.(:vars), &entry("var.#{&1}", "Variable a step sets")) ++
      Enum.map(names.(:path), &entry("path.#{&1}", "Parameter of the path template")) ++
      Enum.map(names.(:context), &entry("context.#{&1}", "Context value")) ++
      error(name_hints) ++
      Enum.map(@caller, fn {field, description} -> entry("caller.#{field}", description) end)
  end

  # The fields a json input's schema declares (`:input_fields`, `{path,
  # type}` with the input's name first in the path).
  defp input_fields(%{input_fields: fields}) when is_list(fields) do
    for {path, type} <- fields, is_binary(path) do
      [input | _rest] = String.split(path, ".", parts: 2)
      kind = if is_binary(type), do: ", #{type}", else: ""
      entry("input.#{path}", "Field of input #{input}#{kind}, from its schema")
    end
  end

  defp input_fields(_name_hints), do: []

  # The error's fields, for a step that runs while an error is handled.
  defp error(%{error: fields}) when is_list(fields) do
    known = MapSet.new(fields, &name/1)

    for {field, description} <- @error,
        MapSet.member?(known, field),
        do: entry("error.#{field}", description)
  end

  defp error(_name_hints), do: []

  @doc """
  The `${…}` references a step editor's template fields offer, as the JSON
  `SuggestInput` reads: `step_entries/1` of its assigns. `literals` come
  first (`json/2`).
  """
  @spec for_step(map(), [map()] | nil) :: String.t() | nil
  def for_step(assigns, literals \\ []), do: json(literals, step_entries(assigns))

  # The parts of the request a cache key reads that `@facts` does not
  # offer, each said as the key reads it.
  @cache_url_parts [
    {"scheme", "The request's scheme: http or https"},
    {"host", "The request's host, without the port"},
    {"port", "The port the request is addressed to, the scheme's default when it names none"},
    {"query", "The request's query string, empty when there is none"}
  ]

  @doc """
  What a cache Key field suggests, as the JSON `SuggestInput` reads: first
  the whole default key as a literal (`cache_key_default/0`), then the
  references `step_entries/1` gives that the key's grammar accepts
  (`Provisional.ResponseCache.key_facts/0` and `key_kinds/0`; a key
  holding any other `${…}` is refused on save), with the URL parts
  (`${scheme}`, `${host}`, `${port}`, `${query}`) after `${path}`, and
  last `${header.<name>}` for the source exchange's request headers and
  the header catalogue's. `${body}` is left out: a Key is read on the
  request head.
  """
  @spec for_cache_key(map()) :: String.t()
  def for_cache_key(assigns) do
    headers =
      assigns
      |> Map.get(:name_hints)
      |> Kernel.||(%{})
      |> Map.get(:request_headers, [])
      |> then(&HeaderSuggestions.names(:request, &1))
      |> Enum.map(
        &entry("header.#{String.downcase(&1.value)}", &1.description || "Request header")
      )

    entries =
      assigns
      |> step_entries()
      |> Enum.filter(&cache_key_reference?(&1.value))
      |> Enum.flat_map(fn
        %{value: "path"} = path ->
          [path | Enum.map(@cache_url_parts, fn {value, text} -> entry(value, text) end)]

        entry ->
          [entry]
      end)

    json([cache_key_default()], entries ++ headers)
  end

  @doc """
  The default key as a cache Key field suggests it: the whole template,
  labelled as what it is, the method and the full URL an empty Key uses.
  """
  @spec cache_key_default() :: map()
  def cache_key_default do
    %{
      value: ResponseCache.default_key(),
      label: "Method and full URL (the default)",
      description: "What an empty Key uses: method, scheme, host, port, path and query"
    }
  end

  @doc "A cache Key field's placeholder: an empty Key is not empty of meaning."
  @spec cache_key_placeholder() :: String.t()
  def cache_key_placeholder, do: "Empty: method and full URL"

  @doc "The line under a cache Key field saying what an empty Key uses."
  @spec cache_key_hint() :: String.t()
  def cache_key_hint,
    do: "Left empty, the key is the method and the full URL: #{ResponseCache.default_key()}"

  defp cache_key_reference?(value) do
    case String.split(value, ".", parts: 2) do
      [fact] -> fact in ResponseCache.key_facts() and fact != "body"
      [kind, _rest] -> kind in ResponseCache.key_kinds() and kind != "body"
    end
  end

  @doc """
  `base/1` of a step editor's `name_hints` and the outputs of its
  `steps_before`, both props of the editor contract: worked out once in a
  render and shared by its fields through `json/2`.
  """
  @spec step_entries(map()) :: [entry()]
  def step_entries(assigns),
    do: base(Map.get(assigns, :name_hints)) ++ steps(Map.get(assigns, :steps_before))

  @doc """
  `entries` as the JSON `SuggestInput` reads, nil when there are none,
  after `literals`: whole values the field may hold as they are (a
  header's typical values, `%{value, description}`), marked
  `literal: true`.
  """
  @spec json([map()] | nil, [entry()]) :: String.t() | nil
  def json(literals, entries) do
    case Enum.map(literals || [], &Map.put(&1, :literal, true)) ++ entries do
      [] -> nil
      all -> Jason.encode!(all)
    end
  end

  @doc "The error fields a step handling an error is told of, for `name_hints`' `:error`."
  @spec error_hints() :: [{String.t(), nil}]
  def error_hints, do: Enum.map(@error, fn {field, _description} -> {field, nil} end)

  @doc "The outputs of the steps before, as suggestion entries."
  @spec steps([map()] | nil) :: [entry()]
  def steps(steps_before) do
    for %{id: id, outputs: outputs} <- steps_before || [],
        output <- outputs,
        reference <- references(id, output) do
      reference
    end
  end

  @doc """
  The constants a field of a parameter of `type` suggests before the
  references, each written as it is (`literal: true`): `true` and `false`
  for a boolean, none for another type.
  """
  @spec literals(String.t() | nil) :: [map()]
  def literals("boolean"),
    do: [
      %{value: "true", label: "true", description: "Boolean true", literal: true},
      %{value: "false", label: "false", description: "Boolean false", literal: true}
    ]

  def literals(_type), do: []

  @doc """
  `base` and the steps' entries as the JSON `SuggestInput` reads, or nil
  when there are none; `literals` (`literals/1`) come first.
  """
  @spec encode([entry()] | nil, [map()] | nil, [map()]) :: String.t() | nil
  def encode(base, steps_before, literals \\ []) do
    case literals ++ (base || []) ++ steps(steps_before) do
      [] -> nil
      entries -> Jason.encode!(entries)
    end
  end

  defp references(id, output) do
    reference = "steps.#{id}.#{output.name}"
    label = "Output of step #{id}: #{output.label}"
    keys = if Map.get(output, :keyed?), do: Map.get(output, :keys) || [], else: []

    [entry(reference, label) | Enum.map(keys, &entry("#{reference}.#{&1}", label))]
  end

  defp entry(value, description),
    do: %{value: value, label: "${#{value}}", description: description}

  defp name({name, _value}), do: name
  defp name(name) when is_binary(name), do: name
end
