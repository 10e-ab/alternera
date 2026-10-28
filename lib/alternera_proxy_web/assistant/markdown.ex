defmodule AlterneraProxyWeb.Assistant.Markdown do
  @moduledoc """
  The agent's answers in the sidebar, rendered from markdown (spec 058
  follow-up): paragraphs, emphasis, lists, code, quotes, headings and
  tables, with its `app:` links live.

  The agent's text can carry whatever recorded traffic talked it into, so
  the parse (`EarmarkParser`, as the user guide uses) is cut down to an
  allowlist before it is serialised by `AlterneraProxyWeb.UserDocs.Html`,
  which escapes every text and attribute value:

    * only the tags in `@allowed` survive, and none of their attributes
      (the parser's table-cell `style`, a code block's language class);
    * raw HTML, which the parser passes through verbatim, is shown as the
      text it is, never as markup;
    * a link is live only when `AppLinks.agent_link/2` accepts its `app:`
      target for the conversation's tenant, and then it is the in-app link
      LiveView navigates (`data-phx-link="redirect"`). Any other link,
      external URLs included, is shown as the markdown the agent wrote,
      its target on one line and cut at 120 characters;
    * an image is shown as its markdown, so nothing is fetched;
    * headings become bold paragraphs: the sidebar is narrow.

  A table the agent writes straight after a line of text, with no blank
  line between, is given one (`table_breaks/1`): the parser only starts a
  table after a blank line and would otherwise show its rows as text with
  `|` in them.
  """

  alias AlterneraProxyWeb.Assistant.AppLinks
  alias AlterneraProxyWeb.UserDocs.Html

  @allowed ~w(p strong em del code pre ul ol li blockquote br hr table thead tbody tr th td)
  @headings ~w(h1 h2 h3 h4 h5 h6)
  @shown_href 120
  @link_class "text-blue-700 dark:text-blue-400 underline underline-offset-2 " <>
                "hover:text-blue-900 dark:hover:text-blue-300"

  @doc "The agent's `text` as safe HTML for the conversation of `tenant_id`."
  @spec to_html(String.t() | nil, String.t() | nil) :: Phoenix.HTML.safe()
  def to_html(nil, _tenant_id), do: Phoenix.HTML.raw("")

  def to_html(text, tenant_id) when is_binary(text) do
    # The parser reports problems (an unclosed fence, say) with the AST it
    # could still build; that AST is what the agent meant, so it is used.
    ast =
      case text |> table_breaks() |> EarmarkParser.as_ast(gfm: true, breaks: true) do
        {:ok, ast, _messages} -> ast
        {:error, ast, _messages} -> ast
      end

    ast |> clean(tenant_id) |> Html.to_html() |> Phoenix.HTML.raw()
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

  defp table_start?(_line, nil, _previous), do: false
  defp table_start?(_line, _next, nil), do: false

  defp table_start?(line, next, previous) do
    Regex.match?(@table_row, line) and Regex.match?(@separator_row, next) and
      String.trim(previous) != "" and not Regex.match?(@table_row, previous)
  end

  defp clean(nodes, tenant_id) when is_list(nodes), do: Enum.map(nodes, &clean(&1, tenant_id))
  defp clean(text, _tenant_id) when is_binary(text), do: text

  # Raw HTML from the agent: its source, as text.
  defp clean({tag, atts, children, %{verbatim: true}}, _tenant_id) when is_binary(tag),
    do: source(tag, atts, children)

  defp clean({"a", atts, children, _meta}, tenant_id), do: link(atts, children, tenant_id)

  defp clean({"img", atts, _children, _meta}, _tenant_id),
    do: "![#{attr(atts, "alt")}](#{attr(atts, "src")})"

  defp clean({tag, _atts, children, _meta}, tenant_id) when tag in @headings,
    do: {"p", [], [{"strong", [], clean(children, tenant_id), %{}}], %{}}

  defp clean({tag, _atts, children, _meta}, tenant_id) when tag in @allowed,
    do: {tag, [], clean(children, tenant_id), %{}}

  # Anything else (a comment, a tag the allowlist leaves out): its text only.
  defp clean({_tag, _atts, children, _meta}, tenant_id) when is_list(children),
    do: clean(children, tenant_id)

  defp clean(_other, _tenant_id), do: ""

  defp link(atts, children, tenant_id) do
    href = attr(atts, "href")

    case AppLinks.agent_link(href, tenant_id) do
      {:ok, path} ->
        atts = [
          {"href", path},
          {"data-phx-link", "redirect"},
          {"data-phx-link-state", "push"},
          {"data-assistant-link", ""},
          {"class", @link_class}
        ]

        {"a", atts, clean(children, tenant_id), %{}}

      :error ->
        label = text_of(children)
        if label == href, do: shown(href), else: "[#{label}](#{shown(href)})"
    end
  end

  # A refused target as the text shows it: on one line, and at most
  # @shown_href characters, so a long or odd target cannot swamp the answer.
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
