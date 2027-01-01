defmodule Alternera.Plugins.Transform do
  @moduledoc """
  Changes the body of the request before it is forwarded, or of the
  response before it is returned. Settings (`settings_schema/0`, cast by
  the SDK, `Alternera.Plugin.Settings`):

      %{"direction" => "response", "actions" => [%{"action" => "json_remove", "field" => "user.password"}]}

  A Transform step changes bodies only, so its list holds body actions of
  `Transform.Body` (`replace`, `append`, `prepend`, `regex_replace`,
  `json_set`, `json_remove`, `json_rename`, `json_merge`), each with the
  fields it reads and no `type`. An entry with a `type` is refused; a
  head rewrite belongs in a Rewrite step (`Plugins.Rewrite`). An action
  that would always be skipped is refused too: the schema refuses an
  unknown one, a JSON action without a field, a `json_rename` without a
  `to`; `Transform.Body.validate/1`, in `settings_opts/1`, a pattern that
  does not compile, a replacement naming a group the pattern lacks, a
  merge value that is not a JSON object and a text value that is an
  object or a list. A value is `:json` in the schema because a number or
  a boolean is taken as its text.

  ## Source and target

  A step reads one value from its `source` and writes the result of its
  actions to its `target`, two `Plugin.Location`s; without actions it
  copies the value. Both default to the body of the step's direction, the
  whole of it, which is the step every Transform was before it had either:

      %{"direction" => "request",
        "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
        "target" => %{"in" => "request_body", "path" => "user.id"}}

  The direction bounds them (`Location.allowed/3`): a request step reads
  and writes the request and the variables; a response step reads
  everything and writes the response and the variables. A request step
  may write the URL (`writes_url: true`), unless it reads the request
  body, which arrives after the request line is set. The actions work on
  text: a value that is not a string (a JSON value read by path, a
  variable) is handed to them as JSON and read back as JSON when it still
  is. A source with nothing there skips the step, saying which. A
  variable, context name or outer pipeline parameter written from a
  header is marked as that header (`header_vars`, `Pipelines.StepVars`),
  all of the variable when the target is a path inside it, and so is the
  `body` output (`header_outputs`).

  ## The plugin model

  The step is a `call/3` step. Its signature (`Plugin.Signature`) reads
  `source` and writes `target`, both from the schema's roles; a default
  (absent) one is its direction's body, which `signature/2` adds. The
  action values are templates. So the phase follows from the signature: a
  step that reads or writes its direction's body runs in that body phase,
  on the decoded body, held only when the tenant's
  `body_transformations_enabled` allows it, within
  `body_inspect_max_bytes` (`Proxy.Streaming.BodyRewrite`); any other step
  runs in the head phase of its direction and holds no body. A response
  step that reads the request body has it kept until the response.

  A step on its own whole body streams through `Transform.Filter`
  (`Plugin.BodyFilter`): `replace`, `append` and `prepend` go before and
  after the body, which passes as it comes. Any other action needs the
  whole body, and so does a value naming a secret (a held request body has
  its secret references resolved as it leaves the proxy, a streamed one
  would not): `stream_hold/1` says why, and the filter applies the actions
  at its finish. A step with a source or target elsewhere holds too, and
  answers writes: the result goes out as its `body` output, which the
  step's To row (its `target`) writes; a step without a `target` writes
  its direction's body itself.

  ## Content type

  `content_type` names the `Content-Type` the message goes on with once
  the step has written its direction's body, for a step whose actions
  change the body's format (a `replace` that puts JSON in place of XML).
  It is the one header a body step writes: a stream's start writes it, and
  a held step's write of it becomes the body's content type
  (`Plugin.CallAdapter`), checked with
  `Alternera.Plugin.check_content_type/1`, which the codec writes into
  the head (`Proxy.Streaming.BodyRewrite.put_content_type/2`). A step whose
  target is not its direction's body ignores it. Without one the header
  stays as it was.
  """

  use Alternera.Plugin,
    id: "transform",
    directional: true,
    streams: true,
    writes_url: true,
    json_doc: true,
    name: "Transform",
    description:
      "Changes the body of the request before it is forwarded, or of the response before it is returned.",
    settings: :cast,
    inline: true

  require Logger

  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings
  alias Alternera.Plugin.Targets
  alias Alternera.Plugins.Transform.Body
  alias Alternera.Plugins.Transform.Filter

  # The keys of an action that hold a value it writes: its templates.
  @value_keys ~w(value replacement)

  @impl true
  def outputs do
    [
      %{
        name: "body",
        label: "Result",
        description: "The value after the actions",
        kind: :body,
        keyed?: false,
        default?: true
      }
    ]
  end

  # Measured with `Plugin.Provisional.HeapPeak` on 8 MB of JSON objects:
  # actions on the bytes (`replace`, `regex_replace`, `append`, `prepend`)
  # peak at 4 to 7 times the body, a JSON action, which parses the body and
  # encodes it again, at 14. The runner claims this much before the step
  # runs (`Plugin.memory_factor/1`).
  @bytes_factor 8
  @json_factor 16

  @impl true
  def memory_factor(settings) do
    actions = if is_map(settings), do: List.wrap(settings["actions"]), else: []

    if Enum.any?(actions, &json_action?/1), do: @json_factor, else: @bytes_factor
  end

  defp json_action?(%{"action" => "json_" <> _rest}), do: true
  defp json_action?(_action), do: false

  # The prepared settings keep the actions the cast kept, and `indexed`,
  # each with its place in the stored list (`Settings.rows/2`): the place
  # its templates have in the step's signature (`["actions", index,
  # "value"]`). A lenient load that left every stored action out leaves
  # the step nothing to do: it is unavailable. A source or target it cannot
  # use, or a content type that is not one header value, refuses the step:
  # reading or writing elsewhere than its settings say, or sending a header
  # the codec cannot, would be worse than not running.
  @impl true
  def settings_opts(%Settings{} = cast) do
    indexed = Settings.rows(cast, ["actions"])

    opts = %{
      direction: cast.side,
      answer?: cast.direction == :answer,
      actions: Enum.map(indexed, &elem(&1, 0))
    }

    with :ok <- action_problems(indexed),
         :ok <- usable(indexed, cast.raw),
         :ok <- source_kept(cast),
         {:ok, values} <- single_target(cast.values),
         {:ok, opts} <- put_own(opts, values, cast) do
      {:ok, indexed(opts, indexed)}
    end
  end

  # What the schema cannot say of an action (`Body.validate/1`).
  defp action_problems(indexed) do
    errors =
      for {action, index} <- indexed,
          {:error, message} <- [Body.validate(action)],
          do: SettingError.new(["actions", index], message)

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp usable([], %{"actions" => [_ | _]}), do: {:error, ["no action is usable"]}
  defp usable(_indexed, _raw), do: :ok

  # A lenient load skips an optional field its checks refuse; a source it
  # skipped would read the step's own body instead, so the step is refused.
  defp source_kept(%Settings{raw: %{"source" => source}, locations: locations})
       when source != nil and not is_map_key(locations, ["source"]),
       do: {:error, [SettingError.new(["source"], "source is not a place this step can read")]}

  defp source_kept(_cast), do: :ok

  # Each action with its stored place and the keys whose value holds a
  # reference: only those are resolved as the step runs.
  defp indexed(opts, indexed) do
    Map.put(
      opts,
      :indexed,
      for {action, index} <- indexed do
        {action, index, for(key <- @value_keys, references?(Map.get(action, key)), do: key)}
      end
    )
  end

  # A one-row To list is the target it names (`Targets.single_target/2`):
  # one row, of the body. The cast parsed the rows and checked each place
  # against the direction.
  defp single_target(values) do
    case Targets.single_target(values, outputs()) do
      {:ok, values} -> {:ok, values}
      {:error, message} -> {:error, [SettingError.new(["targets"], message)]}
    end
  end

  # `routed?`: the settings name a target, which is the step's To row: the
  # host writes the `body` output there (`Plugin.CallAdapter`). Without one
  # the step writes its direction's body itself.
  defp put_own(opts, values, cast) do
    with {:ok, opts} <- put_locations(opts, cast),
         {:ok, content_type} <- content_type(Map.get(values, "content_type")) do
      opts =
        Map.merge(opts, %{content_type: content_type, routed?: Map.has_key?(values, "target")})

      {:ok,
       Map.merge(opts, %{
         in_place?: in_place?(opts),
         summary: summary(opts),
         content_type_writes: content_type_writes(opts)
       })}
    end
  end

  # What every run of a step with a source or target says (`marked/3`),
  # its skipped actions added as it runs.
  defp summary(%{source: source, target: target}) do
    marked(
      %{source: Location.describe(source), target: Location.describe(target)},
      source,
      target
    )
  end

  defp content_type(nil), do: {:ok, nil}
  defp content_type(""), do: {:ok, nil}

  defp content_type(value) do
    case Alternera.Plugin.check_content_type(value) do
      :ok ->
        {:ok, value}

      {:error, reason} ->
        {:error, [SettingError.new(["content_type"], "content_type: #{reason}")]}
    end
  end

  # The cast parsed the source and the target (the To list's one row) and
  # checked them against the direction.
  defp put_locations(%{direction: direction} = opts, %Settings{} = cast) do
    own = %{in: own_body(direction), path: nil}
    source = Map.get(cast.locations, ["source"], own)

    target =
      case cast.targets do
        [%{to: target}] -> target
        _none -> own
      end

    with :ok <- url_after_body(source, target) do
      {:ok, Map.merge(opts, %{source: source, target: target})}
    end
  end

  # A step that reads the request body runs in its body phase, after the
  # request line was sent on its way.
  defp url_after_body(%{in: :request_body}, %{in: :url} = target),
    do:
      {:error,
       [
         SettingError.new(
           ["target"],
           "a step that reads the request body cannot write the " <>
             "#{Location.describe(target)}: the request line is set before the body is read"
         )
       ]}

  defp url_after_body(_source, _target), do: :ok

  defp own_body(:request), do: :request_body
  defp own_body(:response), do: :response_body

  defp own_headers(:request), do: :request_headers
  defp own_headers(:response), do: :response_headers

  # The step every Transform was before source and target: its direction's
  # whole body in, the same body out.
  defp in_place?(%{direction: direction, source: source, target: target}),
    do: source == target and source == %{in: own_body(direction), path: nil}

  # What the step reads and writes beside what its schema derives: a source
  # or target left out is its direction's whole body, and a content type is
  # a write of the message's `Content-Type` when the step writes that body.
  # A step on its own body with no action changes nothing and reads
  # nothing: it runs in its side's head phase, holding no body.
  @impl Alternera.Plugin
  def signature(settings, derived) do
    side = Location.phase_side(derived.direction || :request)
    own = %{in: Location.own_body(side), path: nil}
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)
    target = stored_target(settings)
    source? = Map.has_key?(settings, "source")
    actions? = settings |> Map.get("actions") |> List.wrap() != []

    reads = if source? or (target == :none and not actions?), do: [], else: [own]
    writes = if target != :none or (not source? and not actions?), do: [], else: [own]
    target = if target == :none, do: own, else: target

    %{
      derived
      | reads: derived.reads ++ Enum.map(reads, &%{location: &1, at: []}),
        writes:
          derived.writes ++
            Enum.map(writes, &%{location: &1, at: []}) ++
            content_type_entry(settings, target, own, side)
    }
  end

  # The stored target, from a one-row To list or `"target"`: a location,
  # `:none` when there is none, nil when it does not parse.
  defp stored_target(settings) do
    with {:ok, settings} <- Targets.single_target(settings, outputs()),
         {:ok, target} <- Map.fetch(settings, "target"),
         {:ok, location} <- Location.parse(target) do
      location
    else
      :error -> :none
      {:error, _message} -> nil
    end
  end

  defp content_type_entry(settings, target, own, side) do
    case Map.get(settings, "content_type") do
      type when is_binary(type) and type != "" ->
        if target != nil and Location.body(target) == own.in,
          do: [%{location: content_type_header(side), at: ["content_type"]}],
          else: []

      _none ->
        []
    end
  end

  defp content_type_header(side), do: %{in: own_headers(side), name: "Content-Type"}

  # A step on its own whole body streams unless an action or a value
  # needs the body whole (`Alternera.Plugin`'s "Streaming steps"); the
  # filter then works on it held.
  @doc "Why a step must hold its body; nil when it streams."
  @spec stream_hold(map()) :: String.t() | nil
  def stream_hold(%{actions: actions} = opts) do
    cond do
      not in_place?(opts) ->
        "a From or To needs the whole body"

      holding = Enum.find(actions, &(Body.action_name(&1) not in Body.streaming_actions())) ->
        "#{Body.action_name(holding)} needs the whole body"

      Enum.any?(actions, &names_secret?/1) ->
        "a value names a secret"

      true ->
        nil
    end
  end

  def stream_hold(_opts), do: nil

  # Either key form, as `Body.action_name/1` reads them: an atom-keyed
  # action must not slip past the check.
  defp names_secret?(action) do
    Enum.any?([{"value", :value}, {"replacement", :replacement}], fn {key, atom} ->
      value = Map.get(action, key) || Map.get(action, atom)
      is_binary(value) and String.contains?(value, "{{secret.")
    end)
  end

  # On its own whole body, in a body phase, the step is a stream
  # (`Transform.Filter`); a step without actions there passes the body on,
  # and one whose actions are all JSON edits the body through its document
  # (`json_doc?/1`). Elsewhere it reads its source, applies the actions and
  # answers the result as its `body` output.
  @impl true
  def call(inputs, %{indexed: indexed} = opts, context) do
    actions = resolve_actions(inputs, indexed)

    cond do
      not opts.in_place? ->
        transform_source(inputs, opts, actions)

      # Where the host gave the step a view to read the body from (the
      # runner always does); a caller that hands the body alone gets the
      # filter.
      Map.get(context, :phase) in [:request_body, :response_body] and json_doc?(opts) and
          Map.get(context, :view) != nil ->
        edit_json(inputs, opts, actions, context.phase)

      Map.get(context, :phase) in [:request_body, :response_body] ->
        {first, state} = Filter.new(actions, inputs, %{in: context.phase, path: nil})
        {:stream, first, {Filter, state}, opts.content_type_writes}

      true ->
        {:ok, [], %{skipped: []}}
    end
  end

  @doc """
  Whether a step edits its body only through the body's JSON document
  (`use Alternera.Plugin`'s `json_doc:`): one on its own whole body
  whose actions are all JSON (`Transform.Body.json_only?/1`). Such a step
  is handed a body held in a file unread, and edits it over the file.
  """
  @spec json_doc?(map()) :: boolean()
  def json_doc?(%{in_place?: true, actions: [_ | _] = actions}), do: Body.json_only?(actions)
  def json_doc?(_opts), do: false

  @max_inline_actions 16

  @doc """
  Whether a step returns in time wherever it runs (`use Alternera.Plugin`'s
  `inline:`): not one with a `regex_replace`, whose pattern a user wrote and
  can backtrack for seconds, nor one with more than #{@max_inline_actions}
  actions, since each may walk and write the whole body.
  """
  @spec inline?(map()) :: boolean()
  def inline?(%{actions: actions}) do
    length(actions) <= @max_inline_actions and
      not Enum.any?(actions, &(Body.action_name(&1) == "regex_replace"))
  end

  def inline?(_opts), do: false

  # The actions through the body's document (`Inputs.edit_json/3`), the
  # one the steps before kept when there is one; a body that is not JSON
  # skips them all, as `Transform.Body.apply/2` does. The content type is
  # written whatever the edit did, and a refusal of it is logged without
  # undoing the edit.
  defp edit_json(inputs, opts, actions, phase) do
    own = %{in: phase, path: nil}

    {inputs, skipped} =
      case Inputs.edit_json(inputs, own, &Body.apply_doc(&1, actions)) do
        {:ok, inputs, skipped} ->
          {inputs, skipped}

        {:error, "the body is not JSON"} ->
          {inputs, skip_all(actions, "body is not JSON")}

        {:error, reason} ->
          Logger.warning("Transform could not edit the #{phase} through its document: #{reason}")
          {inputs, skip_all(actions, reason)}
      end

    {:ok, with_writes(inputs, opts.content_type_writes), %{skipped: skipped}}
  end

  defp skip_all(actions, reason),
    do: Enum.map(actions, &%{action: Body.action_name(&1), reason: reason})

  defp with_writes(inputs, writes) do
    Enum.reduce(writes, inputs, fn {location, value}, inputs ->
      case Inputs.with_write(inputs, location, value) do
        {:ok, inputs} ->
          inputs

        {:error, reason} ->
          Logger.warning(
            "Transform could not write #{Location.describe(location)}: #{inspect(reason)}"
          )

          inputs
      end
    end)
  end

  # The content type goes with a write of the direction's body, whole or at
  # a path in it; a step pointed elsewhere ignores it.
  defp content_type_writes(%{content_type: type, target: target, direction: direction})
       when is_binary(type) do
    if Location.body(target) == own_body(direction),
      do: [{content_type_header(direction), type}],
      else: []
  end

  defp content_type_writes(_opts), do: []

  # The source's value with the actions applied, as the step's `body`
  # output; `{:skip, reason}` when there is nothing to read.
  defp transform_source(inputs, %{source: source, target: target} = opts, actions) do
    case Inputs.read(inputs, source) do
      {:ok, value} ->
        {value, skipped} = apply_actions(inputs, value, actions, opts)
        summary = Map.put(opts.summary, :skipped, skipped)
        own = if opts.routed?, do: [], else: [{target, value}]
        {:ok, own ++ opts.content_type_writes, summary, %{outputs: %{"body" => value}}}

      :missing ->
        {:skip, "the #{Location.describe(source)} is not there"}

      {:error, reason} ->
        {:skip, "the #{Location.describe(source)} cannot be read: #{reason}"}
    end
  end

  # A variable, a context name or an outer pipeline parameter written from
  # a header stays that header for the recording and the masking
  # (`Pipelines.StepVars`). A step may write a path inside the variable:
  # the mark covers all of it, and all the headers are redacted key by key
  # at any depth.
  # The step's `body` output holds the same value (`header_outputs`).
  defp marked(summary, %{in: kind, name: name}, to)
       when kind in [:request_headers, :response_headers] do
    mark = if name, do: String.downcase(name), else: "*"
    summary = Map.put(summary, :header_outputs, %{"body" => mark})

    case to do
      %{in: target} when target in [:vars, :context, :outer] ->
        Map.put(summary, :header_vars, %{Location.mark_key(to) => mark})

      _other ->
        summary
    end
  end

  defp marked(summary, _source, _target), do: summary

  # The values an action writes are templates (`Inputs.resolve/2`, by their
  # stored place): `${…}` and the tenant's variables, `{{NAME}}` and
  # `{{secret.NAME}}`, resolved as the step runs; nothing else of an action
  # is (a pattern, a field path). A reference that does not resolve fails
  # the step (`Plugin.UnresolvedVariableError`). A value without a
  # reference is taken as it is.
  defp resolve_actions(inputs, indexed) do
    Enum.map(indexed, fn
      {action, _index, []} ->
        action

      {action, index, keys} ->
        Enum.reduce(keys, action, fn key, action ->
          Map.put(action, key, Inputs.resolve(inputs, ["actions", index, key]))
        end)
    end)
  end

  defp references?(value) when is_binary(value),
    do: String.contains?(value, "${") or String.contains?(value, "{{")

  defp references?(_value), do: false

  defp apply_actions(_inputs, value, [], _opts), do: {value, []}

  # A body's text goes through its document when the steps before kept one
  # (`Inputs.kept_doc/3`), and the document the actions leave is noted for
  # the steps after, when the step writes the body whole itself.
  defp apply_actions(inputs, value, actions, %{source: source, target: target} = opts)
       when is_binary(value) do
    {value, doc, skipped} =
      Body.apply_with_doc(value, actions, Inputs.kept_doc(inputs, source, value))

    if doc != nil and not opts.routed?, do: Inputs.note_doc(inputs, target, doc)
    {value, skipped}
  end

  # A JSON value goes through the actions as JSON text and comes back as
  # JSON when it still is.
  defp apply_actions(_inputs, value, actions, _opts) do
    {text, skipped} = Body.apply(Jason.encode!(value), actions)

    case JsonPath.decode(text) do
      {:ok, json} -> {json, skipped}
      {:error, _reason} -> {text, skipped}
    end
  end

  @impl true
  def editor, do: {:builtin, :transform}

  @impl true
  def describe(settings) when is_map(settings) do
    base = "Transform (#{described_direction(settings)}): #{count(Map.get(settings, "actions"))}"

    described =
      case {settings_location(settings, "source"), settings_location(settings, "target")} do
        {nil, nil} -> base
        {source, target} -> "#{base}, #{source || "its body"} to #{target || "its body"}"
      end

    case Map.get(settings, "content_type") do
      type when is_binary(type) and type != "" -> "#{described}, as #{type}"
      _none -> described
    end
  end

  def describe(_settings), do: "Transform: none"

  defp described_direction(%{"direction" => direction})
       when direction in ["request", "response", "answer"],
       do: direction

  defp described_direction(_settings), do: "no direction"

  defp count([_one]), do: "1 action"
  defp count([_ | _] = actions), do: "#{length(actions)} actions"
  defp count(_none), do: "none"

  defp settings_location(settings, key) when is_map(settings) do
    with %{} = location <- Map.get(settings, key),
         {:ok, parsed} <- Location.parse(location) do
      Location.describe(parsed)
    else
      _ -> nil
    end
  end

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :direction,
        required: true,
        allows: [:request, :response, :answer],
        description:
          "The message the step changes, and so the one phase it runs in; an Implementation's (answer) changes the request, and its writes may reach the response its flow makes."
      },
      # The place the step reads (`Plugin.Signature`); its target is the
      # To list's single-row form, which the `targets` field's role reads.
      "source"
      |> Location.schema_field(
        "Where the step reads the value its actions work on. Defaults to the whole body of its direction. A request step reads the request and the variables; a response step reads every location.",
        false
      )
      |> Map.put(:role, :location),
      Location.schema_field(
        "target",
        "Where the step writes the result. Defaults to the whole body of its direction. A request step writes the request, its URL included unless it reads the request body, and the variables; a response step the response and the variables.",
        false
      ),
      Targets.schema_field(outputs(), "A Transform step takes one row."),
      %{
        key: "actions",
        configurable: false,
        type: :list,
        required: false,
        default: [],
        item_label: "action",
        description:
          "The body actions, applied in order to the decoded body. They run only while the tenant has `body_transformations_enabled` on, on a body within `body_inspect_max_bytes`; otherwise the body is forwarded untouched and the execution records the action as skipped.",
        item: %{tag: "action", variants: Enum.map(Body.actions(), &variant/1)}
      },
      %{
        key: "content_type",
        # It writes the Content-Type header, which the signature names.
        configurable: false,
        type: :string,
        required: false,
        description:
          "The `Content-Type` the message goes on with after a step that writes its direction's body, for actions that change the body's format. One header value; the header stays as it was without one. Ignored for any other target."
      }
    ]
  end

  # One variant per action `Body.actions/0` lists. An action without a
  # clause here fails the schema test rather than going undocumented.
  defp variant(action) do
    {description, fields} = action_schema(action)
    %{value: action, description: description, fields: fields}
  end

  defp action_schema("replace"),
    do: {"Replaces the whole body.", [text_value("The new body.")]}

  defp action_schema("append"),
    do: {"Adds text after the body.", [text_value("The text to add.")]}

  defp action_schema("prepend"),
    do: {"Adds text before the body.", [text_value("The text to add.")]}

  defp action_schema("regex_replace") do
    {"Replaces every match of a regular expression. A pattern that exceeds the backtracking limit on a body is skipped.",
     [
       %{
         key: "pattern",
         type: :string,
         required: true,
         min_length: 1,
         description: "The regular expression; it must compile."
       },
       %{
         key: "replacement",
         type: :json,
         required: false,
         role: :template,
         description:
           "The replacement; `\\1` refers to a group. `${…}` references (`${var.<name>}`, `${steps.<id>.<output>}`, `${path}`, …) and tenant variables (`{{NAME}}`, on the request `{{secret.NAME}}`) resolve in it. Empty when absent."
       }
     ]}
  end

  defp action_schema("json_set") do
    {"Sets a field of a JSON object body, creating missing objects along the path.",
     [
       json_field(),
       %{
         key: "value",
         type: :json,
         required: false,
         role: :template,
         description:
           "Read as JSON (`42` is a number, `\"42\"` a string); text that is not JSON is set as a string. `${…}` references (`${var.<name>}`, `${steps.<id>.<output>}`, `${path}`, …) and tenant variables (`{{NAME}}`, on the request `{{secret.NAME}}`) resolve first."
       }
     ]}
  end

  defp action_schema("json_remove"),
    do: {"Removes a field of a JSON object body.", [json_field()]}

  defp action_schema("json_rename") do
    {"Renames a field of a JSON object body, or moves it to another path. Within one object the key keeps its place; a field that does not exist skips the action.",
     [
       json_field(),
       %{
         key: "to",
         type: :string,
         required: true,
         min_length: 1,
         description:
           "The field's new path, written like `field` (`user.full_name`); a key of that name already in the object is replaced."
       }
     ]}
  end

  defp action_schema("json_merge") do
    {"Merges a JSON object into the body's top-level object, nested objects recursively.",
     [
       %{
         key: "value",
         type: :json,
         required: true,
         role: :template,
         description:
           "A JSON object, as text; `${…}` references and tenant variables (`{{NAME}}`, on the request `{{secret.NAME}}`) resolve in it first."
       }
     ]}
  end

  defp text_value(description),
    do: %{
      key: "value",
      type: :json,
      required: false,
      role: :template,
      description:
        description <>
          " `${…}` references (`${var.<name>}`, `${steps.<id>.<output>}`, `${path}`, …) and tenant variables (`{{NAME}}`, on the request `{{secret.NAME}}`) resolve in it. Empty when absent."
    }

  defp json_field do
    %{
      key: "field",
      type: :string,
      required: true,
      min_length: 1,
      description:
        "A dot path of object keys (`user.address.city`, a leading `$.` ignored); a number addresses an array element."
    }
  end

  # It fails with no type of its own: what is wrong with its settings the
  # save refuses, and what it cannot do when it runs it skips.
  @impl true
  def raises(_settings), do: []
end
