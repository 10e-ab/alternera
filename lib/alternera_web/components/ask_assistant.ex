defmodule AlterneraWeb.Components.AskAssistant do
  @moduledoc """
  Ask the assistant: a button that puts a question about what the user is
  looking at into the assistant's message box, for something the page
  cannot do itself (a drift the Fix drifts wizard cannot fix). The user
  reads it, changes it if they like, and sends it; the assistant then works
  with its own tools and its own review and save.

  The button dispatches `alternera:ask-assistant` with `{text}`, which
  `assets/js/ask_assistant.js` handles: the open sidebar's box takes the
  text after what it holds, or a closed sidebar is opened with the text as
  its box's draft. The click also sets the assistant's place, so the
  message carries where it was asked.

  Like every modal's Assistant button, it is shown only where the page bar's
  toggle exists (`#assistant-toggle`: a super admin while the assistant is
  available), by CSS (`.alternera-ask-assistant` in `assets/css/app.css`),
  since a component has no current user to ask.
  """

  use Phoenix.Component

  import AlterneraWeb.AlterneraButton, only: [alternera_button: 1]
  import AlterneraWeb.Components.Icon, only: [icon: 1]

  alias Phoenix.LiveView.JS

  attr :id, :string, required: true
  attr :text, :string, required: true, doc: "The question, as the user will send it"
  attr :label, :string, default: "Ask the assistant"
  attr :class, :string, default: nil
  attr :variant, :string, default: "outline"
  attr :size, :string, default: "xs"
  attr :icon, :boolean, default: true

  def button(assigns) do
    ~H"""
    <.alternera_button
      id={@id}
      variant={@variant}
      size={@size}
      phx-click={JS.dispatch("alternera:ask-assistant", detail: %{text: @text})}
      title="Put this question in the assistant's message box"
      class={Enum.join(["alternera-ask-assistant", @class || ""], " ")}
    >
      <.icon :if={@icon} name="hero-sparkles" class="h-3.5 w-3.5" />
      {@label}
    </.alternera_button>
    """
  end
end
