defmodule AlterneraProxyWeb.Components.HelpLink do
  @moduledoc """
  A small question-mark link from a UI element into the user guide.

  The target is a topic from `AlterneraProxyWeb.UserDocs.Help`, so the
  template never spells out a docs path and a missing target fails the
  build rather than the click. Navigation is a LiveView `navigate`, which
  keeps the socket and scrolls to the heading.
  """
  use Phoenix.Component

  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  alias AlterneraProxyWeb.UserDocs.Help

  attr :topic, :atom, required: true, doc: "a topic registered in UserDocs.Help"
  attr :label, :string, default: nil, doc: "optional visible text beside the icon"
  attr :class, :string, default: nil
  attr :rest, :global

  def help_link(assigns) do
    title = "Read about #{Help.title(assigns.topic)} in the docs"

    assigns =
      assigns
      |> assign(:path, Help.path(assigns.topic))
      |> assign(:title, title)

    ~H"""
    <.link
      navigate={@path}
      data-help-topic={@topic}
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
