defmodule AlterneraProxy.Pipelines.Explore.Grep do
  @moduledoc """
  A regex over the text of many pipelines at once, the way `grep` works
  over a repository (`Mcp.PipelineExploreTools`, `grep_pipelines`). The
  texts are the ones `get_pipeline_text` gives: a pipeline's YAML
  (`ExportImport.PipelineText`) and its tests as text
  (`Mcp.PipelineTestsText`).

  Each hit names its line and where the line is: in a pipeline, the
  top-level field (`before`, `implementation`, `conditions`, …) and the
  innermost step or node whose `- id:` item holds the line; in a tests
  text, the test. So a hit leads straight to the step to read or change,
  without counting lines.

  A line is matched with a cap on the regex engine's work
  (`:match_limit`), so a pattern that backtracks without end fails that
  line instead of holding the caller; and the search as a whole stops
  after `@time_budget_ms`, answering `timed_out: true` with the hits it
  found, so such a pattern over every line of every pipeline does not
  hold it either.
  """

  @match_limit 1_000_000
  @line_cap 2_000
  @text_cap 300
  @time_budget_ms 5_000

  @type document :: %{
          required(:pipeline) => String.t(),
          required(:pipeline_id) => String.t(),
          required(:kind) => :pipeline | :tests,
          required(:text) => String.t()
        }

  @doc """
  `pattern` compiled: as a regex, or as the text itself with `literal:
  true`; ignoring case unless `case_sensitive: true`.
  """
  @spec compile(String.t(), keyword()) :: {:ok, Regex.t()} | {:error, String.t()}
  def compile(pattern, opts \\ [])

  def compile(pattern, opts) when is_binary(pattern) and pattern != "" do
    source = if Keyword.get(opts, :literal), do: Regex.escape(pattern), else: pattern
    flags = if Keyword.get(opts, :case_sensitive), do: "u", else: "iu"

    case Regex.compile(source, flags) do
      {:ok, regex} -> {:ok, regex}
      {:error, {reason, at}} -> {:error, "The pattern does not compile at #{at}: #{reason}"}
    end
  end

  def compile(_pattern, _opts), do: {:error, "Give a pattern"}

  @doc """
  The hits of `regex` in `documents`. Options: `:context`, the lines shown
  before and after each hit (0 to 5, default 0); `:limit`, the hits
  returned (default 100). Returns the hits in document order, the total
  count and a count per pipeline, so a search with too many hits still
  says where they are: each pipeline with its count and the fields and
  steps (`before/charge`, `description`) or tests its hits are in.
  """
  @spec search([document()], Regex.t(), keyword()) :: map()
  def search(documents, regex, opts \\ []) do
    context = opts |> Keyword.get(:context, 0) |> max(0) |> min(5)
    limit = Keyword.get(opts, :limit, 100)
    deadline = now() + Keyword.get(opts, :time_budget_ms, @time_budget_ms)

    # The deadline is checked before each line: a pattern that backtracks
    # costs up to `@match_limit` steps on every line it tries.
    {late, found} =
      documents
      |> Enum.flat_map(&document_hits(&1, regex, context, deadline))
      |> Enum.split_with(&Map.get(&1, :late))

    {skipped, hits} = Enum.split_with(found, &Map.get(&1, :skipped))

    %{
      matches: Enum.take(hits, limit),
      count: length(hits),
      truncated: length(hits) > limit,
      pipelines: per_pipeline(hits),
      # Lines the pattern took too long on (it backtracks without end).
      skipped_lines: length(skipped),
      # The search stopped at its time budget: the documents after it
      # were not searched.
      timed_out: late != []
    }
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp document_hits(%{text: text} = document, regex, context, deadline) do
    lines = String.split(text, "\n")
    places = places(lines, document.kind)
    indexed = lines |> Enum.with_index() |> Enum.zip(places)

    for {{line, index}, place} <- indexed, hit = match(regex, line, deadline), hit != false do
      base = %{
        pipeline: document.pipeline,
        pipeline_id: document.pipeline_id,
        in: Atom.to_string(document.kind),
        line: index + 1,
        text: cut(line)
      }

      base
      |> Map.merge(place)
      |> with_context(lines, index, context)
      |> mark(hit)
    end
  end

  defp match(regex, line, deadline) do
    if now() > deadline, do: :late, else: run(regex, line)
  end

  defp run(regex, line) do
    case :re.run(head(line), regex.re_pattern, [
           {:match_limit, @match_limit},
           {:capture, :none},
           :report_errors
         ]) do
      :match -> true
      :nomatch -> false
      {:error, _reason} -> :skipped
    end
  end

  # The first `@line_cap` bytes of a line, cut back to a whole character:
  # the regex is compiled for UTF-8, and `:re.run` raises on a subject cut
  # inside a character.
  defp head(line) when byte_size(line) <= @line_cap, do: line

  defp head(line) do
    case :unicode.characters_to_binary(binary_part(line, 0, @line_cap)) do
      {:incomplete, whole, _rest} -> whole
      {:error, whole, _rest} -> whole
      whole -> whole
    end
  end

  defp mark(hit, :skipped), do: Map.put(hit, :skipped, true)
  defp mark(hit, :late), do: Map.put(hit, :late, true)
  defp mark(hit, true), do: hit

  defp with_context(hit, _lines, _index, 0), do: hit

  defp with_context(hit, lines, index, context) do
    from = max(index - context, 0)

    Map.merge(hit, %{
      before: lines |> Enum.slice(from, index - from) |> Enum.map(&cut/1),
      after: lines |> Enum.slice(index + 1, context) |> Enum.map(&cut/1)
    })
  end

  # Each pipeline's hits counted, with where they are: a pipeline that
  # matches only in its description is not one whose steps use the text.
  defp per_pipeline(hits) do
    hits
    |> Enum.group_by(&{&1.pipeline, &1.pipeline_id})
    |> Enum.map(fn {{name, id}, hits} ->
      %{
        pipeline: name,
        pipeline_id: id,
        matches: length(hits),
        in: hits |> Enum.map(&where/1) |> Enum.uniq()
      }
    end)
    |> Enum.sort_by(& &1.pipeline)
  end

  # `field/step` in a pipeline, `tests/<test>` in its tests.
  defp where(%{test: test}), do: "tests/#{test}"
  defp where(%{field: field, step: nil}), do: to_string(field)
  defp where(%{field: field, step: step}), do: "#{field}/#{step}"

  defp cut(line) when byte_size(line) <= @text_cap, do: line
  defp cut(line), do: String.slice(line, 0, @text_cap) <> "…"

  # ── where each line is ────────────────────────────────────────────────

  @doc """
  For each line of a text, where it is: `%{field, step}` in a pipeline's
  YAML, `%{test}` in a tests text (nil where a line is outside any).
  """
  @spec places([String.t()], :pipeline | :tests) :: [map()]
  def places(lines, :pipeline) do
    {places, _state} =
      Enum.map_reduce(lines, {nil, []}, fn line, {field, stack} ->
        {field, stack} = pipeline_line(line, field, stack)
        place = %{field: field, step: step_of(stack)}
        {place, {field, stack}}
      end)

    places
  end

  def places(lines, :tests) do
    # Each item of the list starts with `- ` at the left margin; its name
    # may come on any of its lines.
    items = Enum.chunk_while(lines, [], &test_chunk/2, &{:cont, Enum.reverse(&1), []})

    Enum.flat_map(items, fn item ->
      name = Enum.find_value(item, &test_name/1)
      Enum.map(item, fn _line -> %{test: name} end)
    end)
  end

  defp test_chunk("- " <> _rest = line, []), do: {:cont, [line]}
  defp test_chunk("- " <> _rest = line, acc), do: {:cont, Enum.reverse(acc), [line]}
  defp test_chunk(line, acc), do: {:cont, [line | acc]}

  defp test_name(line) do
    case Regex.run(~r/^(?:- |  )name:\s*(.+?)\s*$/, line) do
      [_line, name] -> unquote_value(name)
      nil -> nil
    end
  end

  defp pipeline_line(line, field, stack) do
    indent = indent(line)
    trimmed = String.trim_leading(line)

    cond do
      trimmed == "" or String.starts_with?(trimmed, "#") ->
        {field, stack}

      indent == 0 ->
        {top_level_key(line) || field, []}

      id = item_id(trimmed) ->
        {field, [{indent, id} | pop(stack, indent)]}

      true ->
        {field, pop(stack, indent)}
    end
  end

  # A line inside a step's item is indented past the item's `- `; one at the
  # dash's column or left of it is outside the item.
  defp pop(stack, indent), do: Enum.drop_while(stack, fn {at, _id} -> at >= indent end)

  defp step_of([{_indent, id} | _rest]), do: id
  defp step_of([]), do: nil

  defp item_id(trimmed) do
    case Regex.run(~r/^- id:\s*(.+?)\s*$/, trimmed) do
      [_line, id] -> unquote_value(id)
      nil -> nil
    end
  end

  defp top_level_key(line) do
    case Regex.run(~r/^([A-Za-z_][A-Za-z0-9_]*):/, line) do
      [_line, key] -> key
      nil -> nil
    end
  end

  defp indent(line), do: byte_size(line) - byte_size(String.trim_leading(line, " "))

  defp unquote_value(value) do
    value
    |> String.trim()
    |> String.trim_leading("'")
    |> String.trim_trailing("'")
    |> String.trim_leading("\"")
    |> String.trim_trailing("\"")
  end
end
