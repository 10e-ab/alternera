defmodule ReactiveProxyWeb.Components.VersionDiff do
  @moduledoc """
  Reusable function components for rendering version diffs.
  """

  use Phoenix.Component

  alias ReactiveProxyWeb.DiffHelper

  @doc """
  Renders a field-level diff between two values.

  ## Attributes
    * `changes` - map of `%{field => %{from: old, to: new}}`
    * `mode` - `:inline` (default) or `:side_by_side`
  """
  attr :changes, :map, required: true
  attr :mode, :atom, default: :inline

  def version_changes(assigns) do
    ~H"""
    <div class="space-y-3">
      <%= if map_size(@changes) == 0 do %>
        <p class="text-sm text-gray-500 dark:text-gray-400 italic">No changes</p>
      <% else %>
        <div
          :for={{field, diff} <- Enum.sort(@changes)}
          class="border border-gray-200 dark:border-gray-700 rounded-lg overflow-hidden"
        >
          <div class="px-3 py-1.5 bg-gray-50 dark:bg-gray-800 border-b border-gray-200 dark:border-gray-700">
            <span class="text-xs font-mono font-semibold text-gray-700 dark:text-gray-300">
              {field}
            </span>
          </div>
          <div class="px-3 py-2">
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
    <div class="flex items-center gap-2 text-sm">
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
    diff_lines = DiffHelper.compute_diff(to_string(assigns.from), to_string(assigns.to))
    assigns = assign(assigns, :diff_lines, diff_lines)

    ~H"""
    <div class="font-mono text-xs space-y-0 overflow-x-auto">
      <div
        :for={{type, line} <- @diff_lines}
        class={[
          "px-2 py-0.5 whitespace-pre",
          type == :added && "bg-green-50 dark:bg-green-900/20 text-green-800 dark:text-green-300",
          type == :removed && "bg-red-50 dark:bg-red-900/20 text-red-800 dark:text-red-300",
          type == :equal && "text-gray-600 dark:text-gray-400",
          type == :separator && "text-gray-400 dark:text-gray-500 italic"
        ]}
      >
        <span :if={type == :added}>+ </span>
        <span :if={type == :removed}>- </span>
        <span :if={type == :equal}>&nbsp; </span>
        {line}
      </div>
    </div>
    """
  end

  defp render_map_diff(assigns) do
    from_str = format_map(assigns.from)
    to_str = format_map(assigns.to)
    diff_lines = DiffHelper.compute_diff(from_str, to_str)
    assigns = assign(assigns, :diff_lines, diff_lines)

    ~H"""
    <div class="font-mono text-xs space-y-0 overflow-x-auto">
      <div
        :for={{type, line} <- @diff_lines}
        class={[
          "px-2 py-0.5 whitespace-pre",
          type == :added && "bg-green-50 dark:bg-green-900/20 text-green-800 dark:text-green-300",
          type == :removed && "bg-red-50 dark:bg-red-900/20 text-red-800 dark:text-red-300",
          type == :equal && "text-gray-600 dark:text-gray-400",
          type == :separator && "text-gray-400 dark:text-gray-500 italic"
        ]}
      >
        <span :if={type == :added}>+ </span>
        <span :if={type == :removed}>- </span>
        <span :if={type == :equal}>&nbsp; </span>
        {line}
      </div>
    </div>
    """
  end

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
