defmodule AlterneraProxyWeb.UserDocs.Html do
  @moduledoc """
  Serialises an `EarmarkParser` AST to HTML for `AlterneraProxyWeb.UserDocs.Builder`.

  Text and attribute values are both HTML-escaped. `Earmark.Transform`,
  which did this job before, spliced attribute values in verbatim
  (CVE-2026-48591): a `"` in a link URL closed the attribute. A node whose
  meta carries `verbatim: true` emits its text children unescaped; the
  parser sets it on raw HTML blocks, and the builder on the Makeup output
  it has already rendered.

  The output is compact: no indentation and no newlines beyond the text's
  own, so no whitespace appears inside inline elements or `pre` blocks.
  Modelled on `ExDoc.DocAST.to_html/1`.
  """

  # https://html.spec.whatwg.org/multipage/syntax.html#void-elements
  @void_elements ~w(area base br col embed hr img input link meta source track wbr)

  @type ast :: [ast_node()] | ast_node()
  @type ast_node ::
          String.t() | {String.t() | :comment, [{String.t(), String.t()}], list(), map()}

  @doc "Renders `ast` to an HTML string."
  @spec to_html(ast()) :: String.t()
  def to_html(ast), do: ast |> to_iodata(false) |> IO.iodata_to_binary()

  defp to_iodata(nodes, verbatim?) when is_list(nodes),
    do: Enum.map(nodes, &to_iodata(&1, verbatim?))

  defp to_iodata(text, true) when is_binary(text), do: text
  defp to_iodata(text, false) when is_binary(text), do: escape(text)

  defp to_iodata({:comment, _atts, lines, _meta}, _verbatim?),
    do: ["<!--", Enum.intersperse(lines, ?\n), "-->"]

  defp to_iodata({tag, atts, _children, _meta}, _verbatim?) when tag in @void_elements,
    do: ["<", tag, attributes(atts), ">"]

  defp to_iodata({tag, atts, children, meta}, _verbatim?) do
    verbatim? = Map.get(meta, :verbatim, false)
    ["<", tag, attributes(atts), ">", to_iodata(children, verbatim?), "</", tag, ">"]
  end

  defp attributes(atts),
    do: Enum.map(atts, fn {name, value} -> [" ", name, "=\"", escape(value), "\""] end)

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
