defmodule ReactiveProxyWeb.UserDocs.Builder do
  @moduledoc """
  Renders one `docs/user/*.md` file into a `ReactiveProxyWeb.UserDocs.Page`.

  Runs at compile time, called from the body of `ReactiveProxyWeb.UserDocs`
  (which is why it is a separate module: a module cannot call its own
  functions while it is being defined). See that module for the rendering
  conventions this implements.
  """

  alias Makeup.Lexers.{ElixirLexer, JsonLexer}
  alias ReactiveProxyWeb.UserDocs.Page

  @lexers %{
    "elixir" => ElixirLexer,
    "iex" => ElixirLexer,
    "json" => JsonLexer
  }

  @doc "Reads, parses and renders the Markdown file at `path`."
  @spec build_page(Path.t()) :: Page.t()
  def build_page(path) do
    {meta, body} = split_front_matter(path, File.read!(path))
    slug = Path.basename(path, ".md")

    for key <- ~w(title section order summary), not Map.has_key?(meta, key) do
      raise ArgumentError, "#{path}: front matter needs `#{key}`"
    end

    {:ok, ast, _messages} = Earmark.as_ast(body, gfm_tables: true, breaks: false)

    # Earmark.Transform.map_ast_with/4 keeps a replaced node's ORIGINAL
    # children, so a node cannot be restructured through it; walk ourselves.
    {ast, {toc, _mermaid_count}} = walk(ast, {[], 0})

    %Page{
      slug: slug,
      title: meta["title"],
      section: meta["section"],
      order: meta["order"],
      summary: meta["summary"],
      html: Earmark.Transform.transform(ast),
      toc: Enum.reverse(toc)
    }
  end

  @doc """
  Makeup CSS for both themes: `light` under `.highlight`, `dark` under
  `[data-theme=dark] .highlight`.
  """
  @spec stylesheet(atom(), atom()) :: String.t()
  def stylesheet(light, dark) do
    Makeup.stylesheet(light, "highlight") <>
      "\n" <>
      (Makeup.stylesheet(dark, "highlight")
       |> String.replace(".highlight", "[data-theme=dark] .highlight"))
  end

  # Post-order: children first, then the node itself, so a node built by
  # transform_node/2 (the screenshot span, the highlighted pre) is final.
  defp walk(nodes, acc) when is_list(nodes), do: Enum.map_reduce(nodes, acc, &walk_node/2)

  defp walk_node(text, acc) when is_binary(text), do: {text, acc}
  defp walk_node({:comment, _, _, _} = comment, acc), do: {comment, acc}

  defp walk_node({tag, atts, children, meta}, acc) do
    {children, acc} = walk(children, acc)
    transform_node({tag, atts, children, meta}, acc)
  end

  # Fenced code: highlight known languages, hand mermaid to the browser.
  defp transform_node({"pre", _, [{"code", atts, [source], _}], _}, {toc, n}) do
    lang = atts |> List.keyfind("class", 0, {"class", nil}) |> elem(1)

    case {lang, Map.fetch(@lexers, lang || "")} do
      {"mermaid", _} ->
        node =
          {"pre",
           [
             {"id", "mermaid-diagram-#{n + 1}"},
             {"class", "mermaid"},
             {"phx-hook", "MermaidDiagram"},
             {"phx-update", "ignore"}
           ], [source], %{}}

        {node, {toc, n + 1}}

      {_, {:ok, lexer}} ->
        inner = Makeup.highlight_inner_html(source, lexer: lexer)
        code = ~s(<code class="language-#{lang}">) <> inner <> "</code>"
        {{"pre", [{"class", "highlight"}], [code], %{verbatim: true}}, {toc, n}}

      _ ->
        {{"pre", [{"class", "plain"}], [{"code", atts, [source], %{}}], %{}}, {toc, n}}
    end
  end

  # Headings: stable ids for deep links, collected into the table of contents.
  defp transform_node({tag, atts, children, meta}, {toc, n}) when tag in ~w(h2 h3) do
    text = ast_text(children)
    id = slugify(text)
    level = if tag == "h2", do: 2, else: 3
    {{tag, [{"id", id} | atts], children, meta}, {[{level, id, text} | toc], n}}
  end

  # Cross-page links stay relative in the Markdown so GitHub renders them too.
  defp transform_node({"a", atts, children, meta}, acc) do
    atts =
      Enum.map(atts, fn
        {"href", href} -> {"href", rewrite_href(href)}
        other -> other
      end)

    {{"a", atts, children, meta}, acc}
  end

  # Images live in docs/user/images and are written relatively so GitHub
  # shows them; the app serves the same files under /images/docs. A
  # `foo-light.<ext>` image implies `foo-dark.<ext>` and both are emitted
  # inside a `.docs-shot` span for the CSS to pick from. The GitHub-only
  # `#gh-light-mode-only` / `#gh-dark-mode-only` suffixes are stripped, and a
  # dark-only image is dropped outright: its light twin already carries it.
  defp transform_node({"img", atts, [], meta}, acc) do
    src = atts |> List.keyfind("src", 0, {"src", ""}) |> elem(1)

    case String.split(src, "#", parts: 2) do
      [_dark, "gh-dark-mode-only"] ->
        {"", acc}

      [src | _suffix] ->
        src = rewrite_image_src(src)
        atts = List.keystore(atts, "src", 0, {"src", src})

        case Regex.run(~r/\A(.*)-light(\.[a-z0-9]+)\z/i, src) do
          [_, base, ext] ->
            light = {"img", [{"data-shot", "light"} | atts], [], meta}
            dark_atts = List.keyreplace(atts, "src", 0, {"src", base <> "-dark" <> ext})
            dark = {"img", [{"data-shot", "dark"} | dark_atts], [], meta}
            {{"span", [{"class", "docs-shot"}], [light, dark], %{}}, acc}

          nil ->
            {{"img", atts, [], meta}, acc}
        end
    end
  end

  defp transform_node(node, acc), do: {node, acc}

  @doc "Where the app serves `docs/user/images/`; see `ReactiveProxyWeb.UserDocs`."
  @spec image_url_prefix() :: String.t()
  def image_url_prefix, do: "/images/docs/"

  defp rewrite_image_src("images/" <> rest), do: image_url_prefix() <> rest
  defp rewrite_image_src(src), do: src

  defp rewrite_href(href) do
    case Regex.run(~r/\A([a-z0-9-]+)\.md(#.*)?\z/, href) do
      [_, slug] -> "/docs/#{slug}"
      [_, slug, anchor] -> "/docs/#{slug}#{anchor}"
      nil -> href
    end
  end

  defp ast_text(children) when is_list(children) do
    Enum.map_join(children, "", fn
      text when is_binary(text) -> text
      {_tag, _atts, inner, _meta} -> ast_text(inner)
      _ -> ""
    end)
  end

  # GitHub's heading-id rules, so `page.md#anchor` links resolve the same
  # way on GitHub and in the app: lowercase, drop everything that is not a
  # letter, digit, space, hyphen or underscore, then spaces become hyphens
  # (runs are NOT collapsed: "a / b" is `a--b` on GitHub too).
  defp slugify(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}\s_-]/u, "")
    |> String.trim()
    |> String.replace(~r/\s/, "-")
  end

  defp split_front_matter(path, content) do
    case String.split(content, ~r/\A---\s*\n(.*?)\n---\s*\n/s, parts: 2, include_captures: true) do
      ["", fence, body] ->
        [_, yaml] = Regex.run(~r/\A---\s*\n(.*?)\n---\s*\n/s, fence)
        {YamlElixir.read_from_string!(yaml), body}

      _ ->
        raise ArgumentError, "#{path}: missing front matter block"
    end
  end
end
