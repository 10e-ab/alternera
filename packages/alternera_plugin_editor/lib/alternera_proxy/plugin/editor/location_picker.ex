defmodule AlterneraProxy.Plugin.Editor.LocationPicker do
  @moduledoc """
  The From and To of a step editor (`TransformEditor`, `Script.Editor`,
  `RequestEditor`): a
  place of the exchange (`AlterneraProxy.Plugin.Location`) picked as a
  kind (a select) and, for it, a name or a JSON path (a text field, with
  the source exchange's header and query names or body paths as
  suggestions, `hints/2`).

  A role (`"source"`, `"target"`) is stored in the step's settings as
  `%{"in" => kind, "name" | "path" => text}` (a variable may have both:
  its name and a path inside it, read or written, from a second field,
  the `-path` input), and left out when it is the
  default, the side's whole body, so a step that keeps it is stored as
  before. Only the kinds the step's side allows are offered
  (`Location.allowed/3`); one stored before a direction switch is shown,
  marked, and refused on save.

  The inputs are named `<prefix>-loc-<role>-in` and
  `<prefix>-loc-<role>-address` and report through the editor's own
  `location` event (or the one `event` names), which hands its params to
  `changed/4`. A caller that knows better than the side what fits (a row
  of a To list, `TargetList`) passes the `kinds` itself; the response
  status, one of them, takes no name. Changing the
  kind clears the field. A field reports alone (its own `phx-change`), so
  its kind is the one stored.

  A source may also name an earlier step's output (`{"in": "steps", "id":
  …, "output": …}`, `Plugin.StepOutputs`): the steps before this one
  (`steps_before`, from `EditorTree.steps_before/2`) each give an option
  per output of their plugin (`outputs/0`), in a "Step output" group of the
  kind select, valued `steps:<id>:<output>`. An output that takes a key
  (`keyed?`: a header, a named output) shows a key field
  (`<prefix>-loc-<role>-key`), suggesting the keys the step is known
  to give it (`keys`, from the plugin's `output_keys/1`), and a path field under it, as a variable
  does; any other output an optional JSON path in the address field.
  A target never offers them: step outputs are read only.

  An Outer pipeline parameter (`{"in": "outer", "name": …}`, spec 059
  Q10, spec 063 D6) is a target only, a name and no path: an inner
  pipeline writes it for the wrappers around it, which declare it as a
  parameter of kind `inner`
  and read it as `input.<name>` after their Continue. It is offered as a
  target on every side and never as a source (`Location.allowed/3`
  refuses reading it); the save refuses a write no wrapper declares
  (`Changes.ValidateDeclarations`).

  Context (`{"in": "context", "name": …}`, spec 063 FR-020) is a source
  on every side, a name and an optional path inside its value. As a
  target it is a name and no path (context is written whole), offered
  only while the pipeline declares context: the pipeline editor puts the
  declared names in the hints (`name_hints[:context]`), which suggest
  them in the name field; without any, the To place is left out unless a
  stored target already names it. The save refuses a write of an
  undeclared name, or from anywhere but Before
  (`Changes.ValidateDeclarations`).
  """
  use Phoenix.Component

  import AlterneraProxy.Plugin.Editor, only: [icon: 1]
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.HeaderSuggestions
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.RowError
  alias AlterneraProxy.Plugin.Targets

  @kinds [
    {"query", "Query parameter"},
    {"request_headers", "Request header"},
    {"request_body", "Request body"},
    {"response_headers", "Response header"},
    {"response_body", "Response body"},
    {"vars", "Variable"},
    {"outer", "Outer pipeline parameter"},
    {"context", "Context"},
    {"path", "Path parameter"}
  ]

  @request_kinds ~w(query request_headers request_body vars outer context path)
  # The kinds named like a variable: a name and a path inside it (context
  # takes the path only when read).
  @named_values ["vars", "context"]
  # The kinds a step reads only, and the ones it writes only
  # (`Plugin.Location.allowed/3`).
  @read_only ["path"]
  @write_only ["outer"]
  # The kinds that keep a name while it is empty (`put/6`).
  @nameless_ok @named_values ++ @write_only
  @bodies ["request_body", "response_body"]

  @doc """
  The kinds a role may name on a side, as `{value, label}`. `side` is the
  step's direction (`Runner.side_direction/2`): `"request"` in Before
  reads and writes the request only, `"response"` in After writes the
  response only, `"answer"` (the own Implementation steps, which make
  the response) reads and writes both (`Plugin.Location.allowed/3`).
  """
  @spec kinds(String.t(), String.t()) :: [{String.t(), String.t()}]
  def kinds("source", "response"), do: readable(@kinds)
  def kinds("source", "answer"), do: readable(@kinds)
  def kinds("source", "request"), do: readable(only(@request_kinds))
  def kinds(_target, "answer"), do: writable(@kinds)
  def kinds(_target, "request"), do: writable(only(@request_kinds))

  def kinds("target", "response"),
    do: only(~w(response_headers response_body vars outer context))

  @doc """
  The kind a role names when nothing is stored: the side's whole body, and
  for an `answer` step the request body it reads and the response body it
  writes (`Plugin.Location.own_body/1`).
  """
  @spec default_body(String.t(), String.t()) :: String.t()
  def default_body("source", "answer"), do: "request_body"
  def default_body(_role, "answer"), do: "response_body"
  def default_body(_role, side), do: "#{side}_body"

  defp only(names), do: Enum.filter(@kinds, fn {kind, _label} -> kind in names end)
  defp writable(kinds), do: Enum.reject(kinds, fn {kind, _label} -> kind in @read_only end)
  defp readable(kinds), do: Enum.reject(kinds, fn {kind, _label} -> kind in @write_only end)

  @doc """
  The settings after a `location` event: `{:ok, settings}` with the role
  the changed input belongs to stored as typed (or dropped as the
  default), `:error` when the event is not a picker's.
  """
  @spec changed(map(), String.t(), map(), String.t()) :: {:ok, map()} | :error
  def changed(%{"_target" => [name]} = params, prefix, settings, side)
      when is_map_key(params, name) do
    with true <- String.starts_with?(name, "#{prefix}-loc-"),
         [role, part] <-
           name |> String.replace_prefix("#{prefix}-loc-", "") |> String.split("-", parts: 2),
         true <- role in ["source", "target"] and part in ["in", "address", "path", "key"] do
      kind = changed_kind(params, prefix, settings, role, side)

      # A field reports alone: the other field of a variable source keeps
      # what is stored.
      stored = Map.get(settings, role) || %{}

      field = fn part -> Map.get(params, "#{prefix}-loc-#{role}-#{part}", "") end

      case step_kind(kind) do
        {:ok, id, output} ->
          {:ok, put_step(settings, role, id, output, step_fields(part, field, stored))}

        :error ->
          {address, path} = place_fields(part, field, stored)
          {:ok, put(settings, role, kind, address, path, side)}
      end
    else
      _ -> :error
    end
  end

  def changed(_params, _prefix, _settings, _side), do: :error

  # A field's own change event carries the field alone: the kind is then
  # the one stored.
  defp changed_kind(params, prefix, settings, role, side) do
    case Map.get(params, "#{prefix}-loc-#{role}-in") do
      kind when is_binary(kind) and kind != "" -> kind
      _absent -> stored_kind(settings, role, side)
    end
  end

  defp place_fields("in", _field, _stored), do: {"", ""}
  defp place_fields("address", field, stored), do: {field.("address"), stored_path(stored)}
  defp place_fields("path", field, stored), do: {Map.get(stored, "name", ""), field.("path")}
  defp place_fields("key", field, stored), do: {field.("key"), stored_path(stored)}

  defp stored_kind(settings, role, side) do
    case Map.get(settings, role) do
      %{"in" => "steps", "id" => id, "output" => output}
      when is_binary(id) and is_binary(output) ->
        step_kind(id, output)

      %{"in" => kind} when is_binary(kind) ->
        kind

      _ ->
        default_body(role, side)
    end
  end

  defp stored_path(%{"in" => kind, "path" => path})
       when kind in @named_values and is_binary(path),
       do: path

  defp stored_path(_stored), do: ""

  @doc """
  The kind select's value for step `id`'s `output`: `steps:<id>:<output>`
  (a step id never holds a colon, `Pipelines.Step`).
  """
  @spec step_kind(String.t(), String.t()) :: String.t()
  def step_kind(id, output), do: "steps:#{id}:#{output}"

  @doc "`{:ok, id, output}` for a `step_kind/2` value, else `:error`."
  @spec step_kind(String.t()) :: {:ok, String.t(), String.t()} | :error
  def step_kind("steps:" <> rest) do
    case String.split(rest, ":", parts: 2) do
      [id, output] when id != "" and output != "" -> {:ok, id, output}
      _ -> :error
    end
  end

  def step_kind(_kind), do: :error

  # A step output's key and path after a field's change: the kind select
  # clears both; a keyed output's key field (`-key`) keeps the stored path
  # and its path field (`-path`) the stored key; any other output's path is
  # the address field.
  defp step_fields("in", _field, _stored), do: {"", ""}
  defp step_fields("address", field, _stored), do: {"", field.("address")}

  defp step_fields("key", field, stored),
    do: {field.("key"), stored_step_field(stored, "path")}

  defp step_fields("path", field, stored),
    do: {stored_step_field(stored, "key"), field.("path")}

  defp stored_step_field(%{"in" => "steps"} = stored, name) do
    case Map.get(stored, name) do
      text when is_binary(text) -> text
      _ -> ""
    end
  end

  defp stored_step_field(_stored, _name), do: ""

  # The id, the output and the key go through `Location.to_settings/1`;
  # the path is kept as typed (trimmed), as a variable's is, so a field
  # being typed into is not rewritten under the cursor.
  defp put_step(settings, role, id, output, {key, path}) do
    key = String.trim(key)
    path = String.trim(path)

    location =
      %{in: :steps, id: id, output: output, key: if(key == "", do: nil, else: key), path: nil}
      |> Location.to_settings()
      |> then(&if(path == "", do: &1, else: Map.put(&1, "path", path)))

    Map.put(settings, role, location)
  end

  defp put(settings, role, kind, address, path, side) do
    # A name or JSON path holds no surrounding space: a pasted one is
    # stored as it will be read. A "Text or a template" (`value`, the Call
    # and Set rows) is the text itself, spaces included.
    address = if kind == "value", do: address, else: String.trim(address)

    location =
      cond do
        kind in @bodies ->
          body_location(kind, address)

        # The query or the headers without a name: all of them (a source).
        # An Outer pipeline parameter is a name only, kept while it is typed.
        kind not in @nameless_ok and String.trim(address) == "" ->
          %{"in" => kind}

        true ->
          named_location(role, kind, address, String.trim(path))
      end

    if location == %{"in" => default_body(role, side)},
      do: Map.delete(settings, role),
      else: Map.put(settings, role, location)
  end

  defp body_location(kind, ""), do: %{"in" => kind}
  defp body_location(kind, address), do: %{"in" => kind, "path" => address}

  # Context is written whole: a target takes no path.
  defp named_location("target", "context", address, _path),
    do: %{"in" => "context", "name" => address}

  defp named_location(_role, kind, address, path) when kind in @named_values and path != "",
    do: %{"in" => kind, "name" => address, "path" => path}

  defp named_location(_role, kind, address, _path), do: %{"in" => kind, "name" => address}

  @doc """
  The suggestions a field gets, by kind, as the `SuggestInput` hook reads
  them (JSON, or nil without any): the source exchange's header and query
  names (`PipelinesLive.NameHints`), its bodies' JSON paths, and the
  parameters of the pipeline's path template (`:path`, which the pipeline
  editor adds). Names only, never values. A header kind offers the
  recorded names first, then the common ones
  (`Editor.HeaderSuggestions`), so it suggests something with no exchange.

  `"vars"` are the variables the pipeline's steps name (`:vars`).
  `"outer"` are the inner parameters the wrappers around the pipeline
  declare (`:outer`), the names an Outer pipeline parameter may write.
  `"template"` is not JSON but the `${…}` references the pipeline knows
  (`TemplateSuggestions.base/1`), which the "Text or a template" kind
  offers with the outputs of the steps before.
  """
  @spec hints(map(), map()) :: %{String.t() => String.t() | list() | nil}
  def hints(name_hints, json_paths) do
    encode = fn
      [] -> nil
      list -> Jason.encode!(list)
    end

    names = fn key -> name_hints |> Map.get(key, []) |> Enum.map(&elem(&1, 0)) end

    %{
      "query" => encode.(names.(:query)),
      "request_headers" => HeaderSuggestions.names_json(:request, names.(:request_headers)),
      "response_headers" => HeaderSuggestions.names_json(:response, names.(:response_headers)),
      "request_body" => encode.(Map.get(json_paths, :request, [])),
      "response_body" => encode.(Map.get(json_paths, :response, [])),
      "vars" => encode.(names.(:vars)),
      "outer" => encode.(names.(:outer)),
      "context" => encode.(names.(:context)),
      "path" => encode.(names.(:path)),
      "template" => TemplateSuggestions.base(name_hints)
    }
  end

  @doc """
  The role a save error is about (`"source"`, `"target"`, `"input"`,
  `"each"`), or nil: the plugins word a location's refusal as
  `Transform source: …`, `Script target: …`, or `Transform: a request
  step cannot read …` / `… cannot write …` for one its direction does
  not allow, and a Request step's as `Request: source: …` /
  `Request: target…` (`Plugin.Location.allowed/3`), and a row of any
  plugin's To list as `Request: To row 2 (…): …` (whatever the plugin
  puts before `To row`, `Plugin.Targets.row_error/1`), a target shown at
  its row by `TargetList` (a one-row list, Transform's, at its target
  picker), and a Set step's row as `Set value 2: …`, which
  `Plugins.Set.Editor` shows at the row; `"input"` is a Call's or a For
  each's input row, `Call: input 2: …` (`Plugin.RowError`), which the
  Call editor shows at the input; `"each"` is a For each's array,
  `For each: each: …`, shown at its Each picker. The pipeline editor
  leaves these out of the step's error box, since the editor shows them
  at their place.
  """
  @spec role_of_error(String.t()) :: String.t() | nil
  def role_of_error(message) when is_binary(message) do
    cond do
      String.starts_with?(message, "For each: each: ") ->
        "each"

      String.starts_with?(message, [
        "Transform source:",
        "Script source:",
        "Request: source:",
        "Return from:"
      ]) ->
        "source"

      String.starts_with?(message, [
        "Transform target:",
        "Script target:",
        "Request: target",
        "Set value "
      ]) ->
        "target"

      Targets.row_error(message) ->
        "target"

      RowError.parse(message, "input") ->
        "input"

      not String.starts_with?(message, ["Transform: ", "Script: "]) ->
        nil

      String.contains?(message, "cannot read") ->
        "source"

      String.contains?(message, ["cannot write", "cannot be written"]) ->
        "target"

      true ->
        nil
    end
  end

  def role_of_error(_message), do: nil

  # At its row the error needs no "Transform target:" in front of it.
  defp shown_error(message) do
    case String.split(
           message,
           ~r/^(?:(?:Transform|Script)(?: source| target)?|Request: (?:source|target)|Return from): /,
           parts: 2
         ) do
      ["", <<first::utf8, rest::binary>>] -> String.upcase(<<first::utf8>>) <> rest
      _ -> message
    end
  end

  @doc """
  Whether a save error names the place `location` picks, though it is not
  worded about a role or a row: a check of the whole pipeline names what a
  step writes in its own words. An Outer pipeline parameter is the inner
  parameter of the pipelines around (`"writes inner parameter a, b
  after …"`, `"inner parameter a is declared …"`). A picker shown such an
  error outlines its fields (`picker/1`'s `errors`).
  """
  @spec names_location?(String.t(), map()) :: boolean()
  def names_location?(message, %{"in" => "outer", "name" => name})
      when is_binary(message) and is_binary(name) and name != "" do
    Regex.match?(
      ~r/\binner parameters?(?:\(s\))? (?:[A-Za-z_]\w*, )*#{Regex.escape(name)}(?![\w])/,
      message
    )
  end

  def names_location?(_message, _location), do: false

  @doc "The first of `errors` about `role` (`role_of_error/1`), or nil."
  @spec error_for([String.t()], String.t()) :: String.t() | nil
  def error_for(errors, role), do: Enum.find(errors || [], &(role_of_error(&1) == role))

  # What the field asks for; a source may leave a query or header name
  # empty for all of them.
  defp placeholder("response_status", _role), do: nil
  defp placeholder("value", _role), do: "Text or a template"
  defp placeholder(kind, _role) when kind in @bodies, do: "JSON path (empty: the whole body)"
  defp placeholder("vars", _role), do: "Variable name"
  defp placeholder("outer", _role), do: "Outer pipeline parameter name"
  defp placeholder("context", _role), do: "Context name"
  defp placeholder("path", _role), do: "Parameter of the path template, e.g. id"
  defp placeholder("error", _role), do: "type, message, step_id, status or attempt"
  defp placeholder("query", "source"), do: "Parameter name (empty: all of them)"
  defp placeholder("query", _role), do: "Parameter name"
  defp placeholder(_headers, "source"), do: "Header name (empty: all of them)"
  defp placeholder(_headers, _role), do: "Header name"

  # A symbol per kind, before the select.
  defp kind_icon("query"), do: "hero-link"
  defp kind_icon(kind) when kind in ["request_headers", "response_headers"], do: "hero-queue-list"
  defp kind_icon(kind) when kind in @bodies, do: "hero-document-text"
  defp kind_icon("vars"), do: "hero-variable"
  defp kind_icon("outer"), do: "hero-arrow-up-on-square"
  defp kind_icon("context"), do: "hero-globe-alt"
  defp kind_icon("response_status"), do: "hero-hashtag"
  defp kind_icon("steps:" <> _rest), do: "hero-arrow-down-on-square"
  defp kind_icon("path"), do: "hero-slash"
  defp kind_icon("value"), do: "hero-pencil"
  defp kind_icon("error"), do: "hero-exclamation-triangle"
  defp kind_icon(_kind), do: "hero-question-mark-circle"

  @doc """
  The grid the pickers sit in, one row each: label, symbol, kind and
  field in columns, so From and To line up and the field takes the rest of
  the width. In a narrow panel the kind select gives way (its text cut)
  before the field gets narrower than 9rem.
  """
  attr :id, :string, required: true
  slot :inner_block, required: true

  def grid(assigns) do
    ~H"""
    <div
      id={@id}
      class="mb-2 grid grid-cols-[auto_auto_minmax(0,max-content)_minmax(9rem,1fr)] items-center gap-x-1.5 gap-y-1.5"
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :role, :string, required: true
  attr :label, :string, required: true
  attr :side, :string, required: true
  attr :settings, :map, required: true
  attr :hints, :map, required: true
  attr :target, :any, required: true
  attr :input_class, :string, required: true

  attr :error, :string, default: nil, doc: "a save error about this role, shown under its row"

  attr :errors, :list,
    default: [],
    doc:
      "the step's save errors: one that names the place picked (`names_location?/2`) outlines the fields, its text in their title (the step's error box says it)"

  attr :kinds, :list,
    default: nil,
    doc: "the kinds offered, as `{value, label}` (default: what the role may name on the side)"

  attr :event, :string, default: "location", doc: "the editor's event the inputs report through"

  attr :paths, :boolean,
    default: true,
    doc: "whether a body takes a JSON path (Transform) or is always whole (Script)"

  attr :steps_before, :list,
    default: [],
    doc:
      "the earlier steps a source may read, `%{id, outputs}` with the plugin's `outputs/0` (`EditorTree.steps_before/2`)"

  @doc "One role's picker: its label, the symbol of its kind, the kind select and the field."
  def picker(assigns) do
    location =
      case Map.get(assigns.settings, assigns.role) do
        %{"in" => _} = location -> location
        _ -> %{"in" => default_body(assigns.role, assigns.side)}
      end

    named_by = Enum.find(assigns.errors || [], &names_location?(&1, location))
    assigns = assign(assigns, marked: assigns.error != nil or named_by != nil, named_by: named_by)

    case step_location(location) do
      {:ok, step} -> step_picker(assigns, location, step)
      :error -> place_picker(assigns, location)
    end
  end

  # A stored step output, read through `Location.parse/1`: its id, output
  # and key. `:error` for any other location.
  defp step_location(%{"in" => "steps"} = location) do
    case Location.parse(location) do
      {:ok, %{in: :steps} = parsed} ->
        {:ok, %{id: parsed.id, output: parsed.output, key: parsed.key}}

      {:error, _reason} ->
        {:ok,
         %{
           id: to_string(location["id"]),
           output: to_string(location["output"]),
           key: location["key"]
         }}
    end
  end

  defp step_location(_location), do: :error

  # The options of the "Step output" group: one per earlier step and output
  # of its plugin. None for a target (read only).
  defp step_options("source", steps_before) do
    for %{id: id, outputs: outputs} <- steps_before, output <- outputs do
      {step_kind(id, output.name), "#{id} · #{output.label}"}
    end
  end

  defp step_options(_role, _steps_before), do: []

  defp step_output(steps_before, id, output) do
    Enum.find_value(steps_before, fn
      %{id: ^id, outputs: outputs} -> Enum.find(outputs, &(&1.name == output))
      _ -> nil
    end)
  end

  defp step_picker(assigns, location, step) do
    meta = step_output(assigns.steps_before, step.id, step.output)
    keyed? = if meta, do: meta.keyed?, else: is_binary(step.key)
    kinds = assigns.kinds || kinds(assigns.role, assigns.side)
    step_options = step_options(assigns.role, assigns.steps_before)
    kind = step_kind(step.id, step.output)

    assigns =
      assign(assigns,
        kind: kind,
        body?: false,
        kinds: kinds,
        step_options: step_options,
        offered?: Enum.any?(step_options, &(elem(&1, 0) == kind)),
        unoffered_label:
          if(assigns.role == "source",
            do: "#{step.id} · output #{step.output} (not a step before this one)",
            else: "#{step.id} · output #{step.output} (read only: not a target)"
          ),
        named?: not match?(%{kind: :status}, meta),
        address_field: if(keyed?, do: "key", else: "address"),
        address: if(keyed?, do: step.key || "", else: Map.get(location, "path", "")),
        var_path?: keyed?,
        var_path: Map.get(location, "path", ""),
        path_label: "path inside it",
        suggestions: if(keyed? and meta, do: nonempty(Map.get(meta, :keys, []))),
        suggest_mode: "value",
        placeholder: step_placeholder(step.output, keyed?)
      )

    render_picker(assigns)
  end

  # Context as a To place only while the pipeline declares a name (its
  # names in the hints), or when the target stored already is one.
  defp without_undeclared_context(kinds, "target", hints, kind) when kind != "context" do
    if Map.get(hints || %{}, "context"),
      do: kinds,
      else: Enum.reject(kinds, &(elem(&1, 0) == "context"))
  end

  defp without_undeclared_context(kinds, _role, _hints, _kind), do: kinds

  defp nonempty([]), do: nil
  defp nonempty(keys), do: keys

  defp step_placeholder("headers", true), do: "Header name"
  defp step_placeholder(_output, true), do: "Output name"
  defp step_placeholder(_output, false), do: "JSON path (empty: the whole value)"

  defp place_picker(assigns, location) do
    kind = location["in"]

    kinds =
      (assigns.kinds || kinds(assigns.role, assigns.side))
      |> without_undeclared_context(assigns.role, assigns.hints, kind)

    step_options = step_options(assigns.role, assigns.steps_before)

    assigns =
      assign(assigns,
        kind: kind,
        kinds: kinds,
        step_options: step_options,
        offered?: kind in Enum.map(kinds, &elem(&1, 0)),
        unoffered_label:
          "#{kind} " <>
            if(assigns.kinds != nil,
              do: "(does not fit here)",
              else: "(not allowed on the #{assigns.side})"
            ),
        address_field: "address",
        path_label:
          if(kind == "context", do: "path inside the value", else: "path inside the variable"),
        body?: kind in @bodies,
        address:
          if(kind in @bodies,
            do: Map.get(location, "path", ""),
            else: Map.get(location, "name", "")
          ),
        named?: kind != "response_status",
        var_path?: kind in @named_values and not (kind == "context" and assigns.role == "target"),
        var_path: Map.get(location, "path", ""),
        suggestions: suggestions(kind, assigns.hints, assigns.steps_before),
        suggest_mode: if(kind == "value", do: "template", else: "value"),
        placeholder: placeholder(kind, assigns.role)
      )

    render_picker(assigns)
  end

  # A "Text or a template" field suggests `${…}` references; the others
  # their kind's names or paths.
  defp suggestions("value", hints, steps_before),
    do: TemplateSuggestions.encode(Map.get(hints, "template"), steps_before)

  defp suggestions(kind, hints, _steps_before), do: Map.get(hints, kind)

  defp render_picker(assigns) do
    ~H"""
    <%!-- `contents`: the label, the symbol, the select and the field are
         cells of the grid around the pickers (`grid/1`), so the rows line up. --%>
    <div id={"#{@prefix}-loc-#{@role}"} class="contents">
      <span class="text-xs font-medium text-gray-700 dark:text-gray-300">
        {@label}
      </span>
      <.icon name={kind_icon(@kind)} class="h-4 w-4 shrink-0 text-gray-500 dark:text-gray-300" />
      <select
        id={"#{@prefix}-loc-#{@role}-in"}
        name={"#{@prefix}-loc-#{@role}-in"}
        phx-change={@event}
        phx-target={@target}
        aria-label={"#{@label}: kind"}
        aria-invalid={@marked && "true"}
        aria-describedby={@error && "#{@prefix}-loc-#{@role}-error"}
        title={@named_by}
        class={[
          "alternera-input-xs w-full min-w-0 truncate",
          @marked && "alternera-input-error"
        ]}
      >
        <option :for={{value, label} <- @kinds} value={value} selected={value == @kind}>
          {label}
        </option>
        <optgroup :if={@step_options != []} label="Step output">
          <option :for={{value, label} <- @step_options} value={value} selected={value == @kind}>
            {label}
          </option>
        </optgroup>
        <option :if={not @offered?} value={@kind} selected>
          {@unoffered_label}
        </option>
      </select>
      <span :if={@body? and not @paths} class="text-xs text-gray-500 dark:text-gray-300">
        the whole body
      </span>
      <span :if={not @named?} class="text-xs text-gray-500 dark:text-gray-300">
        the status code
      </span>
      <.suggest_input
        :if={@named? and (not @body? or @paths)}
        id={"#{@prefix}-loc-#{@role}-#{@address_field}"}
        name={"#{@prefix}-loc-#{@role}-#{@address_field}"}
        value={@address}
        suggestions={@suggestions}
        mode={@suggest_mode}
        phx-change={@event}
        phx-debounce="300"
        phx-target={@target}
        aria-label={"#{@label}: name or path"}
        aria-invalid={@marked && "true"}
        aria-describedby={@error && "#{@prefix}-loc-#{@role}-error"}
        title={@named_by}
        placeholder={@placeholder}
        class={[@input_class, "font-mono", @marked && "!border-red-500"]}
        wrapper_class="min-w-0"
      >
        <input
          :if={@var_path?}
          type="text"
          id={"#{@prefix}-loc-#{@role}-path"}
          name={"#{@prefix}-loc-#{@role}-path"}
          value={@var_path}
          phx-change={@event}
          phx-debounce="300"
          phx-target={@target}
          autocomplete="off"
          aria-label={"#{@label}: #{@path_label}"}
          placeholder="path inside it, e.g. items.0 (optional)"
          class={[@input_class, "font-mono mt-1"]}
        />
      </.suggest_input>
      <p
        :if={@error}
        id={"#{@prefix}-loc-#{@role}-error"}
        role="alert"
        class="col-span-full -mt-0.5 flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
      >
        <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
        {shown_error(@error)}
      </p>
    </div>
    """
  end
end
