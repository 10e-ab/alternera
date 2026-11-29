defmodule AlterneraProxyWeb.Components.HelpLink do
  @moduledoc """
  A small question-mark link from a UI element into the user guide.

  The target is a topic from `AlterneraProxyWeb.UserDocs.Help`, so the
  template never spells out a docs path and a missing target fails the
  build rather than the click. A page the build itself brings, a resource
  package's, has no topic: its helper computes the `path` from the built
  guide instead (`UserDocs.resource_path/1`). Navigation is a LiveView `navigate`, which
  keeps the socket and scrolls to the heading.
  """
  use Phoenix.Component

  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  alias AlterneraProxyWeb.UserDocs.Help

  attr :topic, :atom, default: nil, doc: "a topic registered in UserDocs.Help"

  attr :path, :string,
    default: nil,
    doc:
      "a docs path a helper computed from what the build holds, in place of a topic " <>
        "(a resource package's page, `UserDocs.resource_path/1`)"

  attr :heading, :string, default: nil, doc: "what `path` points at, for the link's title"
  attr :label, :string, default: nil, doc: "optional visible text beside the icon"
  attr :class, :string, default: nil
  attr :rest, :global

  def help_link(assigns) do
    {path, heading} =
      case assigns do
        %{path: path, heading: heading} when is_binary(path) ->
          {path, heading || "this"}

        %{topic: topic} when is_atom(topic) and not is_nil(topic) ->
          {Help.path(topic), Help.title(topic)}
      end

    assigns =
      assigns
      |> assign(:path, path)
      |> assign(:title, "Read about #{heading} in the docs")

    # In the command palette a help link sits with the guide's pages, under
    # Docs, wherever the page puts it.
    ~H"""
    <.link
      navigate={@path}
      data-help-topic={@topic}
      data-palette-section="Docs"
      title={@title}
      aria-label={@title}
      class={[
        "inline-flex items-center gap-1 align-middle rounded",
        "text-gray-400 hover:text-blue-600 dark:text-gray-500 dark:hover:text-blue-300",
        @class
      ]}
      {@rest}
    >
      <.icon name="hero-question-mark-circle" class="w-4 h-4" />
      <span :if={@label} class="text-xs font-normal">{@label}</span>
    </.link>
    """
  end
end
