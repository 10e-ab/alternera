defmodule AlterneraProxy.Plugins.Transform do
  @moduledoc """
  Changes the body of the request before it is forwarded, or of the
  response before it is returned. Settings (`Plugins.Transform.Settings`):

      %{"direction" => "response", "actions" => [%{"action" => "json_remove", "field" => "user.password"}]}

  A Transform step changes bodies only, so its list holds body actions of
  `Transform.Body` (`replace`, `append`, `prepend`, `regex_replace`,
  `json_set`, `json_remove`, `json_rename`, `json_merge`), each with the
  fields it reads and no `type`. An entry with a `type` is refused; a
  head rewrite belongs in a Rewrite step (`Plugins.Rewrite`). An action
  that would always be skipped (an unknown one, a pattern that does not
  compile, a JSON action without a field, a `json_rename` without a
  `to`, a merge value that is not a JSON object) is refused too
  (`Transform.Body.validate/1`).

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
  everything and writes the response and the variables. The actions work
  on text: a value that is not a string (a JSON value read by path, a
  variable) is handed to them as JSON and read back as JSON when it still
  is. A source with nothing there skips the step, saying which. A variable,
  context name or outer pipeline parameter written from a header is marked
  as that header (`header_vars`, `Pipelines.StepVars`), all of the variable
  when the target is a path inside it, and so is the `body` output
  (`header_outputs`).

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

  ## Content type

  `content_type` names the `Content-Type` the message goes on with once
  the step has written its direction's body, for a step whose actions
  change the body's format (a `replace` that puts JSON in place of XML).
  It is handed to the runner as the Script's second return value is
  (`Runner`'s `extra_content_type/2`), checked the same way
  (`AlterneraProxy.Plugin.check_content_type/1`), and the codec writes it
  into the head (`Proxy.Streaming.BodyRewrite.put_content_type/2`). A
  step whose target is not its direction's body ignores it, as the Script
  does for any other target. Without one the header stays as it was.
  """

  use AlterneraProxy.Plugin,
    id: "transform",
    directional: true,
    name: "Transform",
    description:
      "Changes the body of the request before it is forwarded, or of the response before it is returned.",
    feature: nil

  alias AlterneraProxy.Pipelines.TenantVars
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.Plugins.Transform.Body
  alias AlterneraProxy.Plugins.Transform.Settings

  @shape %{name: "Transform", key: :actions, noun: "action"}
  @location_keys ["source", "target"]
  @own_keys @location_keys ++ ["content_type"]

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

  @impl true
  def init(settings) when is_map(settings) do
    with {:ok, settings} <- single_target(settings) do
      {own, rest} = split_own(settings)

      case Settings.init(rest, @shape, &problem/2) do
        {:ok, opts} ->
          case put_own(opts, own) do
            {:ok, opts} -> {:ok, opts}
            {:error, message} -> {:error, [message]}
          end

        {:error, messages} ->
          {:error, messages}
      end
    end
  end

  def init(settings), do: Settings.init(settings, @shape, &problem/2)

  # A stored step: the actions `init/1` would refuse are skipped and named.
  # A source or target it cannot use, or a content type that is not one
  # header value, refuses the step: reading or writing elsewhere than its
  # settings say, or sending a header the codec cannot, would be worse
  # than not running.
  @impl true
  def load(settings) when is_map(settings) do
    with {:ok, settings} <- single_target(settings),
         {own, rest} = split_own(settings),
         {:ok, opts, skipped} <- Settings.load(rest, @shape, &problem/2) do
      case put_own(opts, own) do
        {:ok, opts} -> {:ok, opts, skipped}
        {:error, message} -> {:error, [message]}
      end
    end
  end

  def load(settings), do: Settings.load(settings, @shape, &problem/2)

  # A one-row To list is the target it names (`Targets.single_target/2`).
  defp single_target(settings) do
    case Targets.single_target(settings, outputs()) do
      {:ok, settings} -> {:ok, settings}
      {:error, message} -> {:error, ["Transform: " <> message]}
    end
  end

  # The settings this plugin reads itself, beside the shared shape: the
  # locations and the content type.
  defp split_own(settings) do
    {Map.take(settings, @own_keys), Map.drop(settings, @own_keys)}
  end

  defp put_own(opts, own) do
    with {:ok, opts} <- put_locations(opts, Map.take(own, @location_keys)),
         {:ok, content_type} <- content_type(Map.get(own, "content_type")) do
      {:ok, Map.put(opts, :content_type, content_type)}
    end
  end

  defp content_type(nil), do: {:ok, nil}
  defp content_type(""), do: {:ok, nil}

  defp content_type(value) do
    case AlterneraProxy.Plugin.check_content_type(value) do
      :ok -> {:ok, value}
      {:error, reason} -> {:error, "Transform content_type: #{reason}"}
    end
  end

  defp put_locations(%{direction: direction} = opts, locations) do
    access = if Map.get(opts, :answer?) == true, do: :answer, else: direction

    with {:ok, source} <- location(locations, "source", direction),
         {:ok, target} <- location(locations, "target", direction),
         :ok <- allowed(source, access, :read),
         :ok <- allowed(target, access, :write) do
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

  # A Transform from anything but its body to a variable can run in either
  # phase of its side (`neutral?/1`).
  @impl true
  def neutral?(%{direction: direction, target: %{in: :vars}} = opts),
    do: requirements(opts) == [direction]

  def neutral?(_opts), do: false

  # A phase-neutral Transform that reads a step output or a variable runs
  # after the body step before it (`AlterneraProxy.Plugin`'s `follows?/1`).
  @impl true
  def follows?(opts),
    do: neutral?(opts) and match?(%{source: %{in: kind}} when kind in [:steps, :vars], opts)

  @impl true
  def exchange?(opts), do: not in_place?(opts)

  @impl true
  def keeps_request_body?(%{direction: :response, source: source}),
    do: Location.body(source) == :request_body

  def keeps_request_body?(_opts), do: false

  # A step on its own whole body whose actions are all replace, append and
  # prepend streams (`AlterneraProxy.Plugin`'s "Streaming steps"): the values
  # go before and after the body, which passes as it comes. A value naming
  # a secret holds: a held request body has its secret references resolved
  # as it leaves the proxy (`BodyRewrite`), a streamed one would not.
  @impl true
  def streams?(%{actions: [_ | _] = actions} = opts) do
    cond do
      not in_place?(opts) ->
        {:holds, "a From or To needs the whole body"}

      holding = Enum.find(actions, &(action_name(&1) not in Body.streaming_actions())) ->
        {:holds, "#{action_name(holding)} needs the whole body"}

      Enum.any?(actions, &names_secret?/1) ->
        {:holds, "a value names a secret"}

      true ->
        true
    end
  end

  def streams?(_opts), do: {:holds, "no actions"}

  @impl true
  def stream_init(%{actions: stored} = opts, context) do
    filter = stored |> resolve_actions(context) |> Body.filter()

    case opts do
      %{content_type: type} when is_binary(type) ->
        {:ok, filter.prefix, filter, %{content_type: type}}

      _ ->
        {:ok, filter.prefix, filter}
    end
  end

  @impl true
  def stream_chunk(chunk, %{keep?: true} = filter), do: {:ok, chunk, filter}
  def stream_chunk(_chunk, filter), do: {:ok, [], filter}

  @impl true
  def stream_finish(filter), do: {:ok, filter.suffix, %{skipped: []}}

  defp action_name(action), do: to_string(Map.get(action, "action") || Map.get(action, :action))

  # Either key form, as `action_name/1` reads them: an atom-keyed action
  # must not slip past the check.
  defp names_secret?(action) do
    Enum.any?([{"value", :value}, {"replacement", :replacement}], fn {key, atom} ->
      value = Map.get(action, key) || Map.get(action, atom)
      is_binary(value) and String.contains?(value, "{{secret.")
    end)
  end

  @impl true
  def request(request, opts, context), do: head(request, opts, context)

  @impl true
  def response(response, opts, context), do: head(response, opts, context)

  @impl true
  def request_body(body, opts, context), do: body(body, opts, context)

  @impl true
  def response_body(body, opts, context), do: body(body, opts, context)

  defp body(body, %{actions: stored} = opts, context) do
    actions = resolve_actions(stored, context)

    if in_place?(opts) do
      {:ok, new_body, summary} = run(body, actions)

      # The new body is the step's `body` output: the runner keeps it.
      case extras(opts, %{}) do
        extras when extras == %{} -> {:ok, new_body, summary}
        extras -> {:ok, new_body, summary, extras}
      end
    else
      case transform_source(opts, context) do
        {:ok, value, summary} ->
          {:ok, body, summary,
           extras(opts, %{writes: [{opts.target, value}], values: %{"body" => value}})}

        {:skip, reason} ->
          {:skip, reason}
      end
    end
  end

  # The content type goes with a write of the direction's body, whole or at
  # a path in it; a step pointed elsewhere ignores it.
  defp extras(%{content_type: content_type, target: target, direction: direction}, extras)
       when is_binary(content_type) do
    if Location.body(target) == own_body(direction),
      do: Map.put(extras, :content_type, content_type),
      else: extras
  end

  defp extras(_opts, extras), do: extras

  defp head(message, opts, context) do
    case transform_source(opts, context) do
      {:ok, value, summary} ->
        {:cont, message,
         %{summary: summary, writes: [{opts.target, value}], values: %{"body" => value}}}

      {:skip, reason} ->
        {:skip, reason}
    end
  end

  # The source's value with the actions applied: `{:ok, value, summary}`,
  # or `{:skip, reason}` when there is nothing to read.
  defp transform_source(%{source: source, target: target, actions: actions}, context) do
    actions = resolve_actions(actions, context)

    # A phase the settings do not ask for is called without a view.
    case Location.read(source, Map.get(context, :view) || Location.empty_view()) do
      {:ok, value} ->
        {value, skipped} = apply_actions(value, actions)

        {:ok, value,
         marked(
           %{
             skipped: skipped,
             source: Location.describe(source),
             target: Location.describe(target)
           },
           source,
           target
         )}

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

  # The values an action writes take the tenant's variables (`{{NAME}}`,
  # `{{secret.NAME}}`), resolved as the step runs; nothing else of an
  # action does (a pattern, a field path). A reference that does not
  # resolve fails the step (`Plugin.UnresolvedVariableError`).
  defp resolve_actions(actions, context) do
    case Map.get(context, :tenant_vars) do
      nil ->
        if Enum.any?(actions, &(action_templates(&1) != [])),
          do: Enum.map(actions, &resolve_action(&1, nil)),
          else: actions

      scope ->
        Enum.map(actions, &resolve_action(&1, scope))
    end
  end

  @value_keys ~w(value replacement)

  defp resolve_action(%{} = action, scope) do
    Enum.reduce(@value_keys, action, fn key, acc ->
      case Map.get(acc, key) do
        value when is_binary(value) -> Map.put(acc, key, TenantVars.resolve!(value, scope))
        _ -> acc
      end
    end)
  end

  defp resolve_action(action, _scope), do: action

  defp action_templates(%{} = action) do
    for key <- @value_keys,
        value = Map.get(action, key),
        is_binary(value) and TenantVars.references?(value),
        do: value
  end

  defp action_templates(_action), do: []

  # The values an action writes take references, secrets included on both
  # sides: what a step writes may feed a Request step's call, and a
  # reference that reaches the client instead goes as `{{secret.NAME}}`,
  # never a value nor the exchange's token (`Pipelines.WireSecrets`
  # resolves toward the upstream only and unstamps toward the client).
  @impl true
  def templates(settings) when is_map(settings) do
    for %{} = action <- List.wrap(Map.get(settings, "actions")),
        key <- @value_keys,
        value = Map.get(action, key),
        is_binary(value),
        do: {value, :secret}
  end

  def templates(_settings), do: []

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
  def editor, do: {:builtin, :transform}

  @impl true
  def describe(settings) do
    base = Settings.describe(settings, @shape)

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
      Targets.schema_field(outputs(), "A Transform step takes one row."),
      %{
        key: "actions",
        type: :list,
        required: false,
        description:
          "The body actions, applied in order to the decoded body. They run only while the tenant has `body_transformations_enabled` on, on a body within `body_inspect_max_bytes`; otherwise the body is forwarded untouched and the execution records the action as skipped.",
        item: %{tag: "action", variants: Enum.map(Body.actions(), &variant/1)}
      },
      %{
        key: "content_type",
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
         description: "The regular expression; it must compile."
       },
       %{
         key: "replacement",
         type: :string,
         required: false,
         description:
           "The replacement; `\\1` refers to a group. Tenant variables (`{{NAME}}`, on the request `{{secret.NAME}}`) resolve in it. Empty when absent."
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
           "Read as JSON (`42` is a number, `\"42\"` a string); text that is not JSON is set as a string. Tenant variables (`{{NAME}}`, on the request `{{secret.NAME}}`) resolve first."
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
         type: :string,
         required: true,
         description:
           "A JSON object, as text; tenant variables (`{{NAME}}`, on the request `{{secret.NAME}}`) resolve in it first."
       }
     ]}
  end

  defp text_value(description),
    do: %{
      key: "value",
      type: :string,
      required: false,
      description:
        description <>
          " Tenant variables (`{{NAME}}`, on the request `{{secret.NAME}}`) resolve in it. Empty when absent."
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

  # It fails with no type of its own: what is wrong with its settings the
  # save refuses, and what it cannot do when it runs it skips.
  @impl true
  def raises(_settings), do: []
end
