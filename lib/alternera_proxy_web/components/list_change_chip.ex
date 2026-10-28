defmodule AlterneraProxyWeb.Components.ListChangeChip do
  @moduledoc """
  The two marks of a live Tests or Pipelines list (spec 061,
  `AlterneraProxyWeb.ListChanges`):

    * `list_change_chip/1` — "N changed — not on this page" above the list,
      for records another user changed that the current page, filter or tree
      does not show. It opens a popover listing them (name, who, when) with
      links to the ones that still exist, and can be dismissed.
    * `change_dot/1` — the dot a changed row keeps after its pulse. The
      `ListChangeMarks` hook gives it a title with who and how long ago, and
      tells the page when the pointer has left it.

  Imported by the pages that use them, not by `html_helpers`, so the other
  web modules do not wait for this one to compile.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  alias Phoenix.LiveView.JS

  @doc """
  The "not on this page" chip; renders nothing while `changes` is empty.
  `changes` is `ListChanges`' `off_page_changes`: id → `%{kind, name, text, at}`.
  """
  attr :id, :string, required: true
  attr :changes, :map, required: true
  attr :noun, :string, required: true, doc: ~s|"test" or "pipeline"|

  attr :href, :any,
    required: true,
    doc: "record id → the path that opens it, a route of the same LiveView (patched to)"

  attr :dismiss, :string, required: true, doc: "the event the dismiss button sends"
  attr :target, :any, default: nil, doc: "phx-target of the dismiss event"
  attr :now, :any, default: nil, doc: "the time relative times count from (tests)"

  def list_change_chip(assigns) do
    assigns =
      assigns
      |> assign(:count, map_size(assigns.changes))
      |> assign(:now, assigns.now || DateTime.utc_now())
      |> assign(
        :entries,
        assigns.changes |> Enum.sort_by(fn {_id, c} -> c.at end, {:desc, DateTime})
      )

    ~H"""
    <%!-- Click-away on the chip as a whole: the toggle button is inside it,
         so one click on the button cannot both hide and re-show the popover.
         Both commands work the `hidden` class: JS.hide/JS.toggle set an
         inline display that the class can no longer undo. --%>
    <div
      :if={@count > 0}
      id={@id}
      class="relative inline-flex items-center gap-1"
      phx-click-away={JS.add_class("hidden", to: "##{@id}-popover")}
    >
      <button
        type="button"
        id={"#{@id}-toggle"}
        class="inline-flex items-center gap-1.5 rounded-full px-2.5 py-0.5 text-xs font-medium bg-amber-100 text-amber-800 dark:bg-amber-900/40 dark:text-amber-200 hover:bg-amber-200 dark:hover:bg-amber-900/60"
        phx-click={JS.toggle_class("hidden", to: "##{@id}-popover")}
        aria-haspopup="true"
      >
        <span class="list-change-dot"></span>
        {@count} changed — not on this page
      </button>
      <button
        type="button"
        id={"#{@id}-dismiss"}
        class="text-gray-400 hover:text-gray-600 dark:hover:text-gray-200"
        phx-click={@dismiss}
        phx-target={@target}
        aria-label="Dismiss"
        title="Dismiss"
      >
        <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
      </button>
      <div
        id={"#{@id}-popover"}
        class="hidden absolute left-0 top-full z-20 mt-1 w-80 max-h-72 overflow-y-auto rounded-md border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 shadow-lg"
      >
        <ul class="divide-y divide-gray-100 dark:divide-gray-800 text-sm">
          <li :for={{id, change} <- @entries} id={"#{@id}-item-#{id}"} class="px-3 py-2">
            <%= if change.kind != :deleted and @href.(id) do %>
              <%!-- A patch: the editor is a route of the same page, which
                   keeps its marks and the rest of this chip. --%>
              <.link
                patch={@href.(id)}
                class="font-medium text-blue-600 dark:text-blue-400 hover:underline"
              >
                {change.name || "Unnamed #{@noun}"}
              </.link>
            <% else %>
              <span class="font-medium text-gray-500 dark:text-gray-400 line-through">
                {change.name || "Unnamed #{@noun}"}
              </span>
            <% end %>
            <div class="text-xs text-gray-500 dark:text-gray-400">
              {change.text} · {relative(change.at, @now)}
            </div>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  @doc """
  The dot of a changed row; nothing when `mark` is nil. `mark` is one of
  `ListChanges`' `change_marks`: `%{kind, text, at}`.
  """
  attr :id, :string, required: true, doc: "the record id"
  attr :mark, :map, default: nil

  def change_dot(assigns) do
    ~H"""
    <span
      :if={@mark}
      class="list-change-dot"
      data-change-id={@id}
      data-change-text={@mark.text}
      data-change-at={DateTime.to_iso8601(@mark.at)}
      title={@mark.text}
      aria-label={@mark.text}
    ></span>
    """
  end

  @doc ~s|"just now", "12 s ago", "3 min ago", "2 h ago".|
  @spec relative(DateTime.t(), DateTime.t()) :: String.t()
  def relative(at, now) do
    seconds = max(DateTime.diff(now, at), 0)

    cond do
      seconds < 5 -> "just now"
      seconds < 60 -> "#{seconds} s ago"
      seconds < 3600 -> "#{round(seconds / 60)} min ago"
      true -> "#{round(seconds / 3600)} h ago"
    end
  end
end
