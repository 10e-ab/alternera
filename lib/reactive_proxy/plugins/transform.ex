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
