defmodule AlterneraProxy.Plugin.Editor.CappedText do
  @moduledoc """
  A text shown inline after its label, wrapping anywhere. A long one shows
  its first `cap` characters with "Show more"; the whole text unfolds under
  it in a scrolling box, with "Show less". The execution view's step
  summaries and a plugin host editor's Try trace both show long values
  with it.

  A native `<details>`, so no server round trip and no icon (nothing here
  trips the stream carve-out); `open` is the browser's
  (`JS.ignore_attributes/1`), so a re-render does not fold it again.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @doc """
  `id` is the text's (the `<details>` when long; `-more`, `-less` and
  `-full` follow it inside), `label` goes before the text, `attrs` on the
  outer element and `class` on the line.
  """
  attr :id, :string, required: true
  attr :label, :string, default: ""
  attr :text, :string, required: true
  attr :cap, :integer, required: true
  attr :attrs, :map, default: %{}
  attr :class, :any, default: nil

  def capped_text(assigns) do
    long? = long?(assigns.text, assigns.cap)

    assigns =
      assign(assigns,
        long?: long?,
        head: if(long?, do: String.slice(assigns.text, 0, assigns.cap))
      )

    ~H"""
    <span
      :if={not @long?}
      id={@id}
      class={["font-mono break-all", @class]}
      {@attrs}
    >{@label}{@text}</span>
    <details
      :if={@long?}
      id={@id}
      data-capped
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group mt-1 min-w-0"
      {@attrs}
    >
      <summary class={["cursor-pointer list-none font-mono break-all", @class]}>
        {@label}<span class="group-open:hidden">{@head}…</span>
        <span
          id={"#{@id}-more"}
          data-show-more
          class="ml-1 font-sans font-medium text-blue-600 hover:underline dark:text-blue-400 group-open:hidden"
        >
          Show more
        </span>
        <span
          id={"#{@id}-less"}
          data-show-less
          class="hidden font-sans font-medium text-blue-600 hover:underline dark:text-blue-400 group-open:inline"
        >
          Show less
        </span>
      </summary>
      <%!-- whitespace-pre-wrap shows any whitespace around the value, so the
           formatter must not move it onto a line of its own. --%>
      <div
        id={"#{@id}-full"}
        class="mt-1 font-mono text-xs text-gray-600 dark:text-gray-300 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-2 max-h-96 overflow-auto whitespace-pre-wrap break-all"
        phx-no-format
      >{@text}</div>
    </details>
    """
  end

  @doc "Whether `text` is longer than `cap` characters, so that it folds."
  @spec long?(String.t(), non_neg_integer()) :: boolean()
  def long?(text, cap), do: String.length(text) > cap
end
