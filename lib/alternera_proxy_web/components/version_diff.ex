defmodule AlterneraProxyWeb.Components.VersionDiff do
  @moduledoc """
  Reusable function components for rendering version diffs.
  """

  use Phoenix.Component

  alias AlterneraProxyWeb.DiffHelper

  @doc """
  Renders a field-level diff between two values.

  ## Attributes
    * `changes` - map of `%{field => %{from: old, to: new}}`
    * `mode` - `:inline` (default) or `:side_by_side`
    * `header` - the field's name over its diff (default); false where the
      surrounding row already names it (*Changes in this draft*)

  A text or JSON value is diffed line by line (`DiffHelper.numbered_diff/2`):
  old and new line numbers in a gutter, three lines of context, and the
  words that differ between a removed line and the line it became marked.
  """
  attr :changes, :map, required: true
  attr :mode, :atom, default: :inline
  attr :header, :boolean, default: true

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
          <div class="py-1">
            {render_field_diff(assigns, field, diff)}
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
      is_binary(from) and is_binary(to) and
          (String.contains?(from, "\n") or String.contains?(to, "\n")) ->
        render_text_diff(assigns)

      is_map(from) or is_map(to) ->
        render_map_diff(assigns)

      true ->
        render_simple_diff(assigns)
    end
  end

  defp render_simple_diff(assigns) do
    ~H"""
    <div class="flex items-center gap-2 px-3 py-1 text-sm">
      <span class="bg-red-100 dark:bg-red-900/30 text-red-800 dark:text-red-300 px-2 py-0.5 rounded line-through font-mono">
        {format_value(@from)}
      </span>
      <span class="text-gray-400">&rarr;</span>
      <span class="bg-green-100 dark:bg-green-900/30 text-green-800 dark:text-green-300 px-2 py-0.5 rounded font-mono">
        {format_value(@to)}
      </span>
    </div>
    """
  end

  defp render_text_diff(assigns) do
    diff_lines = DiffHelper.numbered_diff(to_string(assigns.from), to_string(assigns.to))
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

  def diff_lines(assigns), do: render_diff_lines(assign(assigns, :diff_lines, assigns.lines))

  # A table: old and new line numbers, the +/- marker, the line. The
  # changed words of a removed or added line carry a stronger tint. <pre>
  # cells: HEEx leaves their content untouched, so a line keeps its
  # leading spaces.
  defp render_diff_lines(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table class="w-full border-collapse font-mono text-xs">
        <tbody>
          <tr
            :for={line <- @diff_lines}
            data-diff-line={line.type}
            class={[
              line.type == :added &&
                "bg-green-50 dark:bg-green-900/20 text-green-800 dark:text-green-300",
              line.type == :removed && "bg-red-50 dark:bg-red-900/20 text-red-800 dark:text-red-300",
              line.type == :equal && "text-gray-600 dark:text-gray-300",
              line.type == :separator &&
                "bg-gray-50 dark:bg-gray-800/60 text-gray-500 dark:text-gray-400"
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

  defp changed_class(:added), do: "rounded-sm bg-green-200 dark:bg-green-700/60"
  defp changed_class(:removed), do: "rounded-sm bg-red-200 dark:bg-red-700/60"
  defp changed_class(_type), do: nil

  defp line_marker(:added), do: "+"
  defp line_marker(:removed), do: "-"
  defp line_marker(_type), do: ""

  defp format_value(nil), do: "nil"
  defp format_value(val) when is_binary(val), do: val
  defp format_value(val) when is_map(val), do: Jason.encode!(val, pretty: true)
  defp format_value(val) when is_list(val), do: Jason.encode!(val, pretty: true)
  defp format_value(val), do: inspect(val)

  defp format_map(nil), do: "{}"
  defp format_map(val) when is_map(val), do: Jason.encode!(val, pretty: true)
  defp format_map(val) when is_list(val), do: Jason.encode!(val, pretty: true)
  defp format_map(val), do: inspect(val)
end
