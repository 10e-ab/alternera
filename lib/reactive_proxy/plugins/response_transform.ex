defmodule ReactiveProxy.Plugins.ResponseTransform do
  @moduledoc """
  Changes the response before it is returned to the client: headers and
  body. Settings: `%{"transformations" => [...]}` in the stored list form
  (`Plugins.Transform`). The head phase is asked for only when the list has
  a head transformation, the body phase only when it has a `"body"` one, so
  a response nothing changes is passed through as it came.
  """

  use ReactiveProxy.Plugin,
    id: "response_transform",
    name: "Response Transform",
    description: "Changes the response before it is returned to the client.",
    feature: nil

  alias ReactiveProxy.Plugins.Transform

  @impl true
  def init(settings), do: Transform.init_side(settings, "response")

  @impl true
  def requirements(%{transformations: transformations}) do
    Enum.filter(
      [
        Transform.head?(transformations) && :response,
        Transform.body?(transformations) && :response_body
      ],
      & &1
    )
  end

  @impl true
  def response(response, %{transformations: transformations}, _context),
    do: Transform.run_response_head(response, transformations)

  @impl true
  def response_body(body, %{transformations: transformations}, _context),
    do: Transform.run_body(body, transformations)

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.TransformEditor

  @impl true
  def describe(settings), do: Transform.describe_side(settings, "response")
end
