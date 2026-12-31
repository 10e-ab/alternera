defmodule AlterneraWeb.Markdown do
  @moduledoc """
  Markdown a person or the assistant wrote, rendered to safe HTML: the long
  texts of the work module edited in place (`prose/1`, the
  `AlterneraWeb.Components.RecordPage.prose_section/1` of requests,
  systems, people, Solved before, documents and the guest pages) and the
  assistant's answers (`AlterneraWeb.Assistant.Markdown`, through
  `to_html/2`).

  The text can carry anything (recorded traffic talked the assistant into,
  a guest's mail pasted in), so the parse (`EarmarkParser`, as the user
  guide uses, with GitHub's tables and strikethrough and a line break for
  every newline) is cut down to an allowlist before it is serialised by
  `AlterneraWeb.UserDocs.Html`, which escapes every text and attribute
  value:

    * only the tags in `@allowed` survive, and none of their attributes
      (the parser's table-cell `style`, a code block's language class);
    * raw HTML, which the parser passes through verbatim, is shown as the
      text it is, never as markup;
    * a link is live only when the caller's `:link` function accepts its
      target and gives its attributes; any other link is shown as the
      Markdown that was written, its target on one line and cut at 120
      characters;
    * an image is shown as its Markdown, so nothing is fetched;
    * headings (`:headings`) are either moved down to `h4` and `h5`
      (`:shift`, prose: the text sits under its card's `h3`) or made bold
      paragraphs (`:bold`, the assistant's narrow sidebar).

  `prose/1` also draws a code block tagged `mermaid` as a diagram, with the
  user guide's renderer (the `MermaidDiagram` hook, Mermaid's `strict`
  security level, the docs bundle loaded on first use): only the diagram
  types that bundle is budgeted for
  (`AlterneraWeb.UserDocs.Builder.budgeted_mermaid?/1`); any other stays
  a code block, as does one whose source has HTML, a node's `@{…}` settings
  (which can name a picture) or a `%%{…}%%` directive: Mermaid draws those
  as markup of the page. The source is the element's text, escaped like any
  other.

  `prose/1` lets through `http(s)://` links, which open in a new tab with
  `rel="noopener noreferrer"`, and paths in the app (`/systems/…`, not
  `//host`), which LiveView navigates.

  A table written straight after a line of text, with no blank line
  between, is given one (`table_breaks/1`): the parser only starts a table
  after a blank line and would otherwise show its rows as text with `|` in
  them.
  """

  alias AlterneraWeb.UserDocs.Builder
  alias AlterneraWeb.UserDocs.Html

  @allowed ~w(p strong em del code pre ul ol li blockquote br hr table thead tbody tr th td)
  @headings ~w(h1 h2 h3 h4 h5 h6)
  @shown_href 120

  @typedoc "A link's target to the attributes of its live `<a>`, or `:error` to show it as text."
  @type link_fun :: (String.t() -> {:ok, [{String.t(), String.t()}]} | :error)

  @doc """
  A long text of the work module as safe HTML: headings moved to `h4`/`h5`,
  web links and in-app paths live. An empty text is an empty string.
  """
  @spec prose(String.t() | nil) :: Phoenix.HTML.safe()
  def prose(text), do: to_html(text, headings: :shift, link: &prose_link/1, diagrams: true)

  @doc """
  `text` as safe HTML. Options: `:headings` (`:shift` or `:bold`, the
  default), `:link`, a `t:link_fun/0` (by default no link is live), and
  `:diagrams`, true to draw `mermaid` blocks (by default they are code).
  """
  @spec to_html(String.t() | nil, keyword()) :: Phoenix.HTML.safe()
  def to_html(nil, _opts), do: Phoenix.HTML.raw("")

  def to_html(text, opts) when is_binary(text) do
    opts = %{
      headings: Keyword.get(opts, :headings, :bold),
      link: Keyword.get(opts, :link, fn _href -> :error end),
      diagrams: Keyword.get(opts, :diagrams, false),
      # The diagrams' ids: the same text gives the same ids, so a render
      # that changes nothing leaves the drawn diagram in place.
      key: text |> :erlang.md5() |> Base.encode16(case: :lower) |> binary_part(0, 10)
    }

    # The parser reports problems (an unclosed fence, say) with the AST it
    # could still build; that AST is what the writer meant, so it is used.
    ast =
      case text
           |> signature_lines()
           |> table_breaks()
           |> EarmarkParser.as_ast(gfm: true, breaks: true) do
        {:ok, ast, _messages} -> ast
        {:error, ast, _messages} -> ast
      end

    ast |> clean(opts) |> Html.to_html() |> Phoenix.HTML.raw()
  end

  @doc """
  One line of Markdown as plain text, its marks taken off: a heading's
  `#`, a list's or quote's mark, emphasis, code ticks, a link's target
  (its label stays). For a title made from the first line of a text.
  """
  @spec plain_line(String.t()) :: String.t()
  def plain_line(line) when is_binary(line) do
    ast =
      case EarmarkParser.as_ast(line, gfm: true) do
        {:ok, ast, _messages} -> ast
        {:error, ast, _messages} -> ast
      end

    # A line that is only marks (a rule, a picture) keeps its text.
    case ast |> text_of() |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" -> String.trim(line)
      plain -> plain
    end
  end

  @doc """
  The prose rule for a link's target: `http(s)://host…` opens in a new tab,
  a path in the app (one `/`, not `//` or `/\\`) is navigated by LiveView,
  anything else (`javascript:`, `data:`, `mailto:`, a relative path, an
  address with white space or a control character in it) is refused.
  """
  @spec prose_link(String.t()) :: {:ok, [{String.t(), String.t()}]} | :error
  def prose_link(href) when is_binary(href) do
    cond do
      # Browsers drop a tab or line break from an address, so `/<TAB>/host`
      # would be `//host`, another site: an address with any white space or
      # control character is refused, whatever the parser lets through.
      Regex.match?(~r/[\s\x00-\x1f\x7f]/u, href) ->
        :error

      Regex.match?(~r{\Ahttps?://[^\s/?#\\]}i, href) ->
        {:ok, [{"href", href}, {"target", "_blank"}, {"rel", "noopener noreferrer"}]}

      Regex.match?(~r{\A/(?![/\\])}, href) ->
        {:ok, [{"href", href}, {"data-phx-link", "redirect"}, {"data-phx-link-state", "push"}]}

      true ->
        :error
    end
  end

  # A table row (`| … |`) that follows a line of text and is followed by
  # the separator row (`|---|`) gets a blank line before it. Code fences
  # are left as written.
  @table_row ~r/\A\s{0,3}\|/
  @separator_row ~r/\A\s{0,3}\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?\s*\z/
  @fence ~r/\A\s{0,3}(```|~~~)/

  @doc false
  @spec table_breaks(String.t()) :: String.t()
  def table_breaks(text) do
    lines = String.split(text, "\n")
    nexts = tl(lines) ++ [nil]

    {out, _previous, _fenced?} =
      lines
      |> Enum.zip(nexts)
      |> Enum.reduce({[], nil, false}, fn {line, next}, {out, previous, fenced?} ->
        fenced? = if Regex.match?(@fence, line), do: not fenced?, else: fenced?

        out =
          if not fenced? and table_start?(line, next, previous),
            do: [line, "" | out],
            else: [line | out]

        {out, line, fenced?}
      end)

    out |> Enum.reverse() |> Enum.join("\n")
  end

  # A mail's signature delimiter, `--` (or `-- `) on a line of its own, is
  # kept as text: as Markdown it would underline the line above it into a
  # heading (a setext heading), and a pasted mail has one before every
  # signature. Code fences are left as written.
  @signature ~r/\A--[ \t]*\r?\z/

  @doc false
  @spec signature_lines(String.t()) :: String.t()
  def signature_lines(text) do
    {lines, _fenced?} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(false, fn line, fenced? ->
        cond do
          Regex.match?(@fence, line) -> {line, not fenced?}
          not fenced? and Regex.match?(@signature, line) -> {"\\" <> line, fenced?}
          true -> {line, fenced?}
        end
      end)

    Enum.join(lines, "\n")
  end

  defp table_start?(_line, nil, _previous), do: false
  defp table_start?(_line, _next, nil), do: false

  defp table_start?(line, next, previous) do
    Regex.match?(@table_row, line) and Regex.match?(@separator_row, next) and
      String.trim(previous) != "" and not Regex.match?(@table_row, previous)
  end

  # `<br>` is how a label breaks its line; every other tag is refused.
  defp plain_diagram?(source) do
    source = String.replace(source, ~r/<br\s*\/?>/i, "")
    not Regex.match?(~r/<[a-z\/!?]|@\{|%%\{/i, source)
  end

  defp clean(nodes, opts) when is_list(nodes), do: Enum.map(nodes, &clean(&1, opts))
  defp clean(text, _opts) when is_binary(text), do: text

  # Raw HTML: its source, as text.
  defp clean({tag, atts, children, %{verbatim: true}}, _opts) when is_binary(tag),
    do: source(tag, atts, children)

  defp clean({"a", atts, children, _meta}, opts), do: link(atts, children, opts)

  defp clean({"pre", _atts, [{"code", code_atts, [source], _}], _meta}, %{diagrams: true} = opts)
       when is_binary(source) do
    if attr(code_atts, "class") == "mermaid" and
         Builder.budgeted_mermaid?(source) and plain_diagram?(source) do
      {"pre",
       [
         {"id",
          "mermaid-#{opts.key}-#{source |> :erlang.md5() |> Base.encode16(case: :lower) |> binary_part(0, 8)}"},
         {"class", "mermaid"},
         {"phx-hook", "MermaidDiagram"},
         {"phx-update", "ignore"},
         {"data-docs-js", AlterneraWeb.Endpoint.static_path("/assets/js/docs/docs.js")}
       ], [source], %{}}
    else
      {"pre", [], [{"code", [], [source], %{}}], %{}}
    end
  end

  defp clean({"img", atts, _children, _meta}, _opts),
    do: "![#{attr(atts, "alt")}](#{attr(atts, "src")})"

  defp clean({tag, _atts, children, _meta}, %{headings: :shift} = opts) when tag in @headings,
    do: {shifted(tag), [], clean(children, opts), %{}}

  defp clean({tag, _atts, children, _meta}, opts) when tag in @headings,
    do: {"p", [], [{"strong", [], clean(children, opts), %{}}], %{}}

  defp clean({tag, _atts, children, _meta}, opts) when tag in @allowed,
    do: {tag, [], clean(children, opts), %{}}

  # Anything else (a comment, a tag the allowlist leaves out): its text only.
  defp clean({_tag, _atts, children, _meta}, opts) when is_list(children),
    do: clean(children, opts)

  defp clean(_other, _opts), do: ""

  # `#` and `##` are the text's sections, `###` and below its small,
  # uppercase subheads: both sit under the card's own `h3`.
  defp shifted(tag) when tag in ~w(h1 h2), do: "h4"
  defp shifted(_tag), do: "h5"

  defp link(atts, children, opts) do
    href = attr(atts, "href")

    case opts.link.(href) do
      {:ok, link_atts} ->
        {"a", link_atts, clean(children, opts), %{}}

      :error ->
        label = text_of(children)
        if label == href, do: shown(href), else: "[#{label}](#{shown(href)})"
    end
  end

  # A refused target as the text shows it: on one line, and at most
  # @shown_href characters, so a long or odd target cannot swamp the text.
  defp shown(href) do
    href = String.replace(href, ~r/\s+/u, " ")

    if String.length(href) > @shown_href,
      do: String.slice(href, 0, @shown_href - 1) <> "…",
      else: href
  end

  defp source(tag, atts, children) do
    attributes = Enum.map_join(atts, "", fn {name, value} -> ~s( #{name}="#{value}") end)
    "<#{tag}#{attributes}>#{text_of(children)}</#{tag}>"
  end

  defp attr(atts, name) do
    case List.keyfind(atts, name, 0) do
      {^name, value} -> value
      nil -> ""
    end
  end

  defp text_of(nodes) when is_list(nodes), do: Enum.map_join(nodes, "", &text_of/1)
  defp text_of(text) when is_binary(text), do: text
  defp text_of({_tag, _atts, children, _meta}), do: text_of(children)
  defp text_of(_other), do: ""
end
