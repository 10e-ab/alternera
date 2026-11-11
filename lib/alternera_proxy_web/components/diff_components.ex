defmodule AlterneraProxyWeb.Components.DiffComponents do
  @moduledoc """
  The line diff view of a body: the text `AlterneraProxy.Testing.ResponseDiffer`
  produces (lines prefixed `"  "`, `"- "` or `"+ "`) with removed lines red,
  added lines blue and, with `context_lines`, only the changed lines and that
  many lines around each, gaps marked `···`.

  Two surfaces use it: the Tests page's stale-mock review modal and the
  pipeline editor's preview, which diffs a body before and after the
  pipeline's steps. The assertion diff in the expanded exchange's Test
  Execution section colours its lines with `line_class/2` too, and so does
  `VersionDiff`'s numbered line diff (version history, release compare,
  what an agent changed in the editor).

  Every line class carries its light and its `dark:` colours. The container
  is the caller's; each one uses the same light panel with a dark
  counterpart: `bg-gray-50 dark:bg-gray-900 border border-gray-200
  dark:border-gray-700 rounded`.
  """
  use Phoenix.Component

  @doc """
  Whether a diff in `ResponseDiffer`'s format has a removed or an added line.
  """
  @spec changed_lines?(String.t() | nil) :: boolean()
  def changed_lines?(diff) when is_binary(diff) do
    diff
    |> String.split("\n")
    |> Enum.any?(&(String.starts_with?(&1, "+ ") or String.starts_with?(&1, "- ")))
  end

  def changed_lines?(nil), do: false

  @doc "A diff, one coloured line per diff line."
  attr :id, :string, default: nil
  attr :diff, :string, required: true
  attr :class, :string, default: ""
  attr :context_lines, :integer, default: nil

  attr :ignored_lines, :any,
    default: MapSet.new(),
    doc: "indexes of changed lines covered by ignore rules, rendered muted"

  def colorized_diff(assigns) do
    all_lines =
      (assigns.diff || "")
      |> String.split("\n")
      |> Enum.with_index()
      |> Enum.map(fn {line, index} ->
        type =
          cond do
            String.starts_with?(line, "+ ") -> :added
            String.starts_with?(line, "- ") -> :removed
            true -> :unchanged
          end

        {type, line, MapSet.member?(assigns.ignored_lines, index)}
      end)

    lines =
      if assigns.context_lines do
        filter_diff_context(all_lines, assigns.context_lines)
      else
        all_lines
      end

    assigns = assign(assigns, :lines, lines)

    ~H"""
    <pre
      id={@id}
      tabindex="0"
      role="region"
      aria-label="Diff"
      class={["p-4 text-xs font-mono overflow-x-auto whitespace-pre", @class]}
    ><code><%= for {type, line, ignored?} <- @lines do %><span class={line_class(type, ignored?)}>{line}<span
      :if={ignored?}
      class="ml-3 text-[10px] uppercase tracking-wide text-gray-500"
    >ignored</span>
    </span><% end %></code></pre>
    """
  end

  @doc """
  The classes of one diff line of `type` (`:added`, `:removed`,
  `:separator` or anything else for an unchanged line); `ignored?` mutes a
  changed line.
  """
  @spec line_class(atom(), boolean()) :: String.t()
  def line_class(type, true) when type in [:added, :removed],
    do: "text-gray-400 dark:text-gray-500 line-through"

  # On the dark theme a bright colour at a low alpha, not a dark one: a
  # fifth of red-900 over the dark grey panel read as brown.
  def line_class(:added, _),
    do: "text-blue-800 bg-blue-100 dark:text-blue-300 dark:bg-blue-500/15"

  def line_class(:removed, _),
    do: "text-red-800 bg-red-100 dark:text-red-300 dark:bg-red-500/15"

  def line_class(:separator, _), do: "text-gray-400 dark:text-gray-600"
  def line_class(_, _), do: "text-gray-700 dark:text-gray-400"

  defp filter_diff_context(lines, context) do
    indexed = Enum.with_index(lines)

    change_indices =
      indexed
      |> Enum.filter(fn {{type, _, _}, _idx} -> type in [:added, :removed] end)
      |> Enum.map(fn {_, idx} -> idx end)
      |> MapSet.new()

    if MapSet.size(change_indices) == 0 do
      []
    else
      visible =
        Enum.reduce(change_indices, MapSet.new(), fn idx, acc ->
          range = max(0, idx - context)..min(length(lines) - 1, idx + context)
          Enum.reduce(range, acc, &MapSet.put(&2, &1))
        end)

      indexed
      |> Enum.filter(fn {_, idx} -> MapSet.member?(visible, idx) end)
      |> Enum.reduce({[], -1}, fn {line, idx}, {acc, last_idx} ->
        acc =
          if last_idx >= 0 and idx > last_idx + 1 do
            [{:separator, "···", false} | acc]
          else
            acc
          end

        {[line | acc], idx}
      end)
      |> elem(0)
      |> Enum.reverse()
    end
  end
end
