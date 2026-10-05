defmodule ReactiveProxy.Plugins.RequestTransform do
  @moduledoc """
  Changes the request before it is forwarded: headers, path, query, host,
  protocol and body. Settings: `%{"transformations" => [...]}` in the stored
  list form (`Plugins.Transform`). The body phase is asked for only when the
  list has a `"body"` transformation.
  """

  use ReactiveProxy.Plugin,
    id: "request_transform",
    name: "Request Transform",
    description: "Changes the request before it is forwarded to the upstream.",
    feature: nil

  alias ReactiveProxy.Plugins.Transform

  @impl true
  def init(settings), do: Transform.init_side(settings, "request")

  @impl true
  def requirements(%{transformations: transformations}),
    do: if(Transform.body?(transformations), do: [:request_body], else: [])

  @impl true
  def request(request, %{transformations: transformations}, _context),
    do: Transform.run_request_head(request, transformations)

  @impl true
  def request_body(body, %{transformations: transformations}, _context),
    do: Transform.run_body(body, transformations)

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.TransformEditor

  @impl true
  def describe(settings), do: Transform.describe_side(settings, "request")
end
