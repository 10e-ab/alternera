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

  The step runs in one phase, `request_body/3` or `response_body/3` by its
  direction, on the decoded body, and asks for it only when it has a
  action: a codec holds a body only for a step that asks. Whether
  it is held at all is the tenant's `body_transformations_enabled`, within
  `body_inspect_max_bytes`; see `Proxy.Streaming.BodyRewrite`.
  """

  use ReactiveProxy.Plugin,
    id: "transform",
    name: "Transform",
    description:
      "Changes the body of the request before it is forwarded, or of the response before it is returned.",
    feature: nil

  alias ReactiveProxy.Plugins.Transform.Body
  alias ReactiveProxy.Plugins.Transform.Settings

  @shape %{name: "Transform", key: :actions, noun: "action"}

  @impl true
  def init(settings), do: Settings.init(settings, @shape, &problem/2)

  # A stored step: the actions `init/1` would refuse are skipped and named.
  @impl true
  def load(settings), do: Settings.load(settings, @shape, &problem/2)

  @impl true
  def requirements(%{direction: :request, actions: [_ | _]}), do: [:request_body]
  def requirements(%{direction: :response, actions: [_ | _]}), do: [:response_body]
  def requirements(_opts), do: []

  @impl true
  def request_body(body, %{actions: actions}, _context), do: run(body, actions)

  @impl true
  def response_body(body, %{actions: actions}, _context), do: run(body, actions)

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.TransformEditor

  @impl true
  def describe(settings), do: Settings.describe(settings, @shape)

  @impl true
  def settings_schema do
    [
      Settings.direction_field(),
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
