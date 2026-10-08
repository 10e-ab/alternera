defmodule ReactiveProxy.Plugins.Transform do
  @moduledoc """
  Changes the body of the request before it is forwarded, or of the
  response before it is returned. Settings (`Plugins.Transform.Settings`):

      %{"direction" => "response", "actions" => [%{"action" => "json_remove", "field" => "user.password"}]}

  A Transform step changes bodies only, so its list holds body actions of
  `Transform.Body` (`replace`, `append`, `prepend`, `regex_replace`,
  `json_set`, `json_remove`, `json_merge`), each with the fields it reads
  and no `type`. An entry with a `type` is refused; a head rewrite
  belongs in a Rewrite step (`Plugins.Rewrite`). An action that would
  always be skipped (an unknown one, a pattern that does not
  compile, a JSON action without a field, a merge value that is not a JSON
  object) is refused too (`Transform.Body.validate/1`).

  ## Source and target

  A step reads one value from its `source` and writes the result of its
  actions to its `target`, two `Plugins.Location`s; without actions it
  copies the value. Both default to the body of the step's direction, the
  whole of it, which is the step every Transform was before it had either:

      %{"direction" => "request",
        "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
        "target" => %{"in" => "request_body", "path" => "user.id"}}

  The direction bounds them (`Location.allowed/3`): a request step reads
  and writes the request and the variables; a response step reads
  everything and writes the response and the variables. The actions work
  on text: a value that is not a string (a JSON value read by path, a
  variable) is handed to them as JSON and read back as JSON when it still
  is. A source with nothing there skips the step, saying which.

  ## Phases

  A step whose source or target is its direction's body runs in that body
  phase, `request_body/3` or `response_body/3`, on the decoded body: a
  codec holds a body only for a step that asks, and whether it is held at
  all is the tenant's `body_transformations_enabled`, within
  `body_inspect_max_bytes` (`Proxy.Streaming.BodyRewrite`). Any other step
  runs in the head phase of its direction and holds no body. A response
  step that reads the request body has it kept until the response
  (`keeps_request_body?/1`). A step that changes nothing (its source is
  its target and it has no actions) runs in no phase.
  """

  use ReactiveProxy.Plugin,
    id: "transform",
    directional: true,
    name: "Transform",
    description:
      "Changes the body of the request before it is forwarded, or of the response before it is returned.",
    feature: nil

  alias ReactiveProxy.Plugins.JsonPath
  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Plugins.Transform.Body
  alias ReactiveProxy.Plugins.Transform.Settings

  @shape %{name: "Transform", key: :actions, noun: "action"}
  @location_keys ["source", "target"]

  @impl true
  def init(settings) when is_map(settings) do
    {locations, rest} = split_locations(settings)

    case Settings.init(rest, @shape, &problem/2) do
      {:ok, opts} ->
        case put_locations(opts, locations) do
          {:ok, opts} -> {:ok, opts}
          {:error, message} -> {:error, [message]}
        end

      {:error, messages} ->
        {:error, messages}
    end
  end

  def init(settings), do: Settings.init(settings, @shape, &problem/2)

  # A stored step: the actions `init/1` would refuse are skipped and named.
  # A source or target it cannot use refuses the step: reading or writing
  # elsewhere than its settings say would be worse than not running.
  @impl true
  def load(settings) when is_map(settings) do
    {locations, rest} = split_locations(settings)

    with {:ok, opts, skipped} <- Settings.load(rest, @shape, &problem/2) do
      case put_locations(opts, locations) do
        {:ok, opts} -> {:ok, opts, skipped}
        {:error, message} -> {:error, [message]}
      end
    end
  end

  def load(settings), do: Settings.load(settings, @shape, &problem/2)

  defp split_locations(settings) do
    {Map.take(settings, @location_keys), Map.drop(settings, @location_keys)}
  end

  defp put_locations(%{direction: direction} = opts, locations) do
    with {:ok, source} <- location(locations, "source", direction),
         {:ok, target} <- location(locations, "target", direction),
         :ok <- allowed(source, direction, :read),
         :ok <- allowed(target, direction, :write) do
      {:ok, Map.merge(opts, %{source: source, target: target})}
    end
  end

  defp location(locations, key, direction) do
    case Map.fetch(locations, key) do
      :error ->
        {:ok, %{in: own_body(direction), path: nil}}

      {:ok, settings} ->
        case Location.parse(settings) do
          {:ok, location} -> {:ok, location}
          {:error, message} -> {:error, "Transform #{key}: #{message}"}
        end
    end
  end

  defp allowed(location, direction, access) do
    case Location.allowed(location, direction, access) do
      :ok -> :ok
      {:error, message} -> {:error, "Transform: #{message}"}
    end
  end

  defp own_body(:request), do: :request_body
  defp own_body(:response), do: :response_body

  # The step every Transform was before source and target: its direction's
  # whole body in, the same body out.
  defp in_place?(%{direction: direction, source: source, target: target}),
    do: source == target and source == %{in: own_body(direction), path: nil}

  # Before source and target: a step prepared (and embedded by a compile)
  # without them works on its direction's whole body.
  defp in_place?(_opts), do: true

  @impl true
  def requirements(%{direction: direction, actions: actions} = opts) do
    own = own_body(direction)

    cond do
      Map.get(opts, :source, :default) == Map.get(opts, :target, :default) and actions == [] ->
        []

      in_place?(opts) or Location.body(opts.source) == own or Location.body(opts.target) == own ->
        [own]

      true ->
        [direction]
    end
  end

  def requirements(_opts), do: []

  @impl true
  def exchange?(opts), do: not in_place?(opts)

  @impl true
  def keeps_request_body?(%{direction: :response, source: source}),
    do: Location.body(source) == :request_body

  def keeps_request_body?(_opts), do: false

  @impl true
  def request(request, opts, context), do: head(request, opts, context)

  @impl true
  def response(response, opts, context), do: head(response, opts, context)

  @impl true
  def request_body(body, opts, context), do: body(body, opts, context)

  @impl true
  def response_body(body, opts, context), do: body(body, opts, context)

  defp body(body, %{actions: actions} = opts, context) do
    if in_place?(opts) do
      run(body, actions)
    else
      case transform_source(opts, context) do
        {:ok, value, summary} -> {:ok, body, summary, %{writes: [{opts.target, value}]}}
        {:skip, reason} -> {:skip, reason}
      end
    end
  end

  defp head(message, opts, context) do
    case transform_source(opts, context) do
      {:ok, value, summary} ->
        {:cont, message, %{summary: summary, writes: [{opts.target, value}]}}

      {:skip, reason} ->
        {:skip, reason}
    end
  end

  # The source's value with the actions applied: `{:ok, value, summary}`,
  # or `{:skip, reason}` when there is nothing to read.
  defp transform_source(%{source: source, target: target, actions: actions}, context) do
    # A phase the settings do not ask for is called without a view.
    case Location.read(source, Map.get(context, :view) || Location.empty_view()) do
      {:ok, value} ->
        {value, skipped} = apply_actions(value, actions)

        {:ok, value,
         %{
           skipped: skipped,
           source: Location.describe(source),
           target: Location.describe(target)
         }}

      :missing ->
        {:skip, "the #{Location.describe(source)} is not there"}

      {:error, reason} ->
        {:skip, "the #{Location.describe(source)} cannot be read: #{reason}"}
    end
  end

  defp apply_actions(value, []), do: {value, []}
  defp apply_actions(value, actions) when is_binary(value), do: Body.apply(value, actions)

  # A JSON value goes through the actions as JSON text and comes back as
  # JSON when it still is.
  defp apply_actions(value, actions) do
    {text, skipped} = Body.apply(Jason.encode!(value), actions)

    case JsonPath.decode(text) do
      {:ok, json} -> {json, skipped}
      {:error, _reason} -> {text, skipped}
    end
  end

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.TransformEditor

  @impl true
  def describe(settings) do
    base = Settings.describe(settings, @shape)

    case {settings_location(settings, "source"), settings_location(settings, "target")} do
      {nil, nil} -> base
      {source, target} -> "#{base}, #{source || "its body"} to #{target || "its body"}"
    end
  end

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
      Settings.direction_field(),
      Location.schema_field(
        "source",
        "Where the step reads the value its actions work on. Defaults to the whole body of its direction. A request step reads the request and the variables; a response step reads every location.",
        false
      ),
      Location.schema_field(
        "target",
        "Where the step writes the result. Defaults to the whole body of its direction. A request step writes the request and the variables; a response step the response and the variables.",
        false
      ),
      %{
        key: "actions",
        type: :list,
        required: false,
        description:
          "The body actions, applied in order to the decoded body. They run only while the tenant has `body_transformations_enabled` on, on a body within `body_inspect_max_bytes`; otherwise the body is forwarded untouched and the execution records the action as skipped.",
        item: %{tag: "action", variants: Enum.map(Body.actions(), &variant/1)}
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
         description: "The regular expression; it must compile."
       },
       %{
         key: "replacement",
         type: :string,
         required: false,
         description: "The replacement; `\\1` refers to a group. Empty when absent."
       }
     ]}
  end

  defp action_schema("json_set") do
    {"Sets a field of a JSON object body, creating missing objects along the path.",
     [
       json_field(),
       %{
         key: "value",
         type: :string,
         required: false,
         description:
           "Read as JSON (`42` is a number, `\"42\"` a string); text that is not JSON is set as a string."
       }
     ]}
  end

  defp action_schema("json_remove"),
    do: {"Removes a field of a JSON object body.", [json_field()]}

  defp action_schema("json_merge") do
    {"Merges a JSON object into the body's top-level object, nested objects recursively.",
     [
       %{
         key: "value",
         type: :string,
         required: true,
         description: "A JSON object, as text."
       }
     ]}
  end

  defp text_value(description),
    do: %{
      key: "value",
      type: :string,
      required: false,
      description: description <> " Empty when absent."
    }

  defp json_field do
    %{
      key: "field",
      type: :string,
      required: true,
      description:
        "A dot path of object keys (`user.address.city`, a leading `$.` ignored); a number addresses an array element."
    }
  end

  defp run(body, actions) do
    {new_body, skipped} = Body.apply(body, actions)
    {:ok, new_body, %{skipped: skipped}}
  end

  defp problem(action, _direction) do
    case Settings.value(action, "type", :type) do
      nil ->
        case Body.validate(action) do
          :ok -> nil
          {:error, message} -> message
        end

      type when type in ["body", :body] ->
        ~s{a Transform action has no "type"; drop "type": "body"}

      type ->
        "#{inspect(type)} belongs in a Rewrite step; a Transform step changes the body"
    end
  end
end
