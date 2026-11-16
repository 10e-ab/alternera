defmodule AlterneraProxyWeb.Components.VersionDiff do
  @moduledoc """
  Reusable function components for rendering version diffs.
  """

  use Phoenix.Component

  alias AlterneraProxyWeb.Components.DiffComponents
  alias AlterneraProxyWeb.DiffHelper

  @doc """
  Renders a field-level diff between two values.

  ## Attributes
    * `changes` - map of `%{field => %{from: old, to: new}}`
    * `mode` - `:inline` (default) or `:side_by_side`
    * `header` - the field's name over its diff (default); false where the
      surrounding row already names it (*Changes in this draft*)
    * `max_height` - the Tailwind max-height of each field's diff box
      (`max-h-96`, 24rem, by default), or nil for no cap where the
      surrounding panel scrolls already

  A text or JSON value is diffed line by line (`DiffHelper.numbered_diff/2`):
  old and new line numbers in a gutter, three lines of context, and the
  words that differ between a removed line and the line it became marked.
  With a cap, each field's diff scrolls inside its box, both ways
  (`data-field-diff`), so one long body (a recorded call's, a document's)
  leaves the fields after it in view: the box owns the horizontal scroll
  too, where a line diff would otherwise put its scrollbar at the bottom
  of the whole table, out of view. The box takes keyboard focus
  (`tabindex="0"`, named after the field) so it can be scrolled without a
  mouse.
  """
  attr :changes, :map, required: true
  attr :mode, :atom, default: :inline
  attr :header, :boolean, default: true
  attr :max_height, :any, default: "max-h-96", doc: "a max-h-* class, or nil for no cap"

  def version_changes(assigns) do
    ~H"""
    <div class="space-y-3">
      <%= if map_size(@changes) == 0 do %>
        <p class="text-sm text-gray-500 dark:text-gray-300 italic">No changes</p>
      <% else %>
        <div
          :for={{field, diff} <- Enum.sort(@changes)}
          class="border border-gray-200 dark:border-gray-700 rounded-lg overflow-hidden"
        >
          <div
            :if={@header}
            class="px-3 py-1.5 bg-gray-50 dark:bg-gray-800 border-b border-gray-200 dark:border-gray-700"
          >
            <span class="text-xs font-mono font-semibold text-gray-700 dark:text-gray-300">
              {field}
            </span>
          </div>
          <div
            class={[@max_height && [@max_height, "overflow-auto overscroll-contain"], "py-1"]}
            data-field-diff={field}
            tabindex={@max_height && "0"}
            role={@max_height && "region"}
            aria-label={@max_height && "Changes to #{field}"}
          >
            {render_field_diff(assign(assigns, :own_x_scroll, is_nil(@max_height)), field, diff)}
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  defp render_field_diff(assigns, _field, %{from: from, to: to}) do
    assigns = assign(assigns, :from, from)
    assigns = assign(assigns, :to, to)

    cond do
      # Text on both sides, or text added or removed: a line diff, the
      # missing side empty.
      text_or_nil?(from) and text_or_nil?(to) and
          (multiline?(from) or multiline?(to)) ->
        render_text_diff(assigns)

      is_map(from) or is_map(to) ->
        render_map_diff(assigns)

      true ->
        render_simple_diff(assigns)
    end
  end

  # Text added or removed whole is every line added or removed: a diff
  # against "" would also mark an empty line as gone.
  defp text_diff(nil, to), do: whole_lines(to, :added)
  defp text_diff(from, nil), do: whole_lines(from, :removed)
  defp text_diff(from, to), do: DiffHelper.numbered_diff(from, to)

  defp whole_lines(text, type) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.map(fn {line, number} ->
      %{
        type: type,
        old: if(type == :removed, do: number),
        new: if(type == :added, do: number),
        segments: [{:eq, line}]
      }
    end)
  end

  defp text_or_nil?(value), do: is_nil(value) or is_binary(value)
  defp multiline?(value), do: is_binary(value) and String.contains?(value, "\n")

  defp render_simple_diff(assigns) do
    ~H"""
    <%!-- Top-aligned: a long new value wraps over many lines, and the
         old one (or "(none)") stays by its first line. --%>
    <div class="flex items-start gap-2 px-3 py-1 text-sm" data-simple-diff>
      <span class="bg-red-100 dark:bg-red-500/15 text-red-800 dark:text-red-300 px-2 py-0.5 rounded line-through font-mono">
        {format_value(@from)}
      </span>
      <span class="text-gray-400">&rarr;</span>
      <span class="bg-blue-100 dark:bg-blue-500/15 text-blue-800 dark:text-blue-300 px-2 py-0.5 rounded font-mono">
        {format_value(@to)}
      </span>
    </div>
    """
  end

  defp render_text_diff(assigns) do
    diff_lines = text_diff(assigns.from, assigns.to)
    assigns = assign(assigns, :diff_lines, diff_lines)

    render_diff_lines(assigns)
  end

  defp render_map_diff(assigns) do
    diff_lines = DiffHelper.numbered_diff(format_map(assigns.from), format_map(assigns.to))
    assigns = assign(assigns, :diff_lines, diff_lines)

    render_diff_lines(assigns)
  end

  @doc """
  A line diff (`DiffHelper.numbered_diff/2`'s lines) as this module draws
  a field's: old and new line numbers, a +/- marker, the changed words
  tinted.
  """
  attr :lines, :list, required: true

  def diff_lines(assigns),
    do:
      assigns
      |> assign(:diff_lines, assigns.lines)
      |> assign(:own_x_scroll, true)
      |> render_diff_lines()

  # A table: old and new line numbers, the +/- marker, the line, coloured
  # by `DiffComponents.line_class/2` (removed red, added blue) so every
  # diff on the site reads alike. The changed words of a removed or added
  # line carry a stronger tint of the same colour. <pre>
  # cells: HEEx leaves their content untouched, so a line keeps its
  # leading spaces.
  defp render_diff_lines(assigns) do
    ~H"""
    <%!-- Its own horizontal scroll, unless a capped field box scrolls it. --%>
    <div class={@own_x_scroll && "overflow-x-auto"}>
      <table class="w-full border-collapse font-mono text-xs">
        <tbody>
          <tr
            :for={line <- @diff_lines}
            data-diff-line={line.type}
            class={[
              DiffComponents.line_class(line.type, false),
              line.type == :separator && "bg-gray-50 dark:bg-gray-800/60"
            ]}
          >
            <td class="w-10 select-none pr-2 text-right align-top text-gray-400 dark:text-gray-500">
              {line.old}
            </td>
            <td class="w-10 select-none border-r border-gray-200 pr-2 text-right align-top text-gray-400 dark:border-gray-700 dark:text-gray-500">
              {line.new}
            </td>
            <td class="w-5 select-none pl-2 align-top">{line_marker(line.type)}</td>
            <td class="pr-3">
              <pre class="whitespace-pre"><span
                  :for={{kind, text} <- line.segments}
                  class={kind == :changed && changed_class(line.type)}
                >{text}</span></pre>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp changed_class(:added), do: "rounded-sm bg-blue-200 dark:bg-blue-500/40"
  defp changed_class(:removed), do: "rounded-sm bg-red-200 dark:bg-red-500/40"
  defp changed_class(_type), do: nil

  defp line_marker(:added), do: "+"
  defp line_marker(:removed), do: "-"
  defp line_marker(_type), do: ""

  # No value on that side (a field added or removed).
  defp format_value(nil), do: "(none)"
  defp format_value(val) when is_binary(val), do: val
  defp format_value(val) when is_map(val), do: Jason.encode!(val, pretty: true)
  defp format_value(val) when is_list(val), do: Jason.encode!(val, pretty: true)
  defp format_value(val), do: inspect(val)

  defp format_map(nil), do: "{}"
  defp format_map(val) when is_map(val), do: Jason.encode!(val, pretty: true)
  defp format_map(val) when is_list(val), do: Jason.encode!(val, pretty: true)
  defp format_map(val), do: inspect(val)
end
