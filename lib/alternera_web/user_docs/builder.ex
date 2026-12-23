defmodule AlterneraWeb.UserDocs.Builder do
  @moduledoc """
  Renders one page of the user guide — a `docs/user/*.md` file or the
  Markdown a generator emits — into a `AlterneraWeb.UserDocs.Page`.

  Runs at compile time, called from the body of `AlterneraWeb.UserDocs`
  (which is why it is a separate module: a module cannot call its own
  functions while it is being defined). See that module for the rendering
  conventions this implements, and
  `specs/039-user-guide-full/contracts/front-matter.md` for the front
  matter rules. Every rule is enforced here with an `ArgumentError` naming
  the page and the offending key, so a broken page fails `mix compile`.
  """

  alias Alternera.Licensing
  alias AlterneraWeb.UserDocs.{Html, Page, ShellLexer, YamlLexer}
  alias Makeup.Lexers.{ElixirLexer, JsonLexer}

  @lexers %{
    "elixir" => ElixirLexer,
    "iex" => ElixirLexer,
    "json" => JsonLexer,
    "yaml" => YamlLexer,
    "yml" => YamlLexer,
    "bash" => ShellLexer,
    "sh" => ShellLexer,
    "shell" => ShellLexer
  }

  # The sections of the guide, in reading order. A page naming any other
  # section fails to build.
  @section_names [
    "Basics",
    "Traffic control",
    "Pipeline plugins",
    "Testing",
    "Tenant administration",
    "Resource packages",
    "Installation administration",
    "Observatory",
    "Programmatic access",
    "Reference"
  ]

  # Diagram types the docs bundle is budgeted for; see
  # scripts/check_docs_bundle_size.sh and contracts/diagram-bundle.md.
  # Adding one means extending that script's ROOT_PREFIXES and, if needed,
  # its budget in the same change.
  @mermaid_keywords ~w(sequenceDiagram flowchart graph stateDiagram stateDiagram-v2)

  @required_keys ~w(title section order summary)

  # The placeholder an `app:` link may carry for the current tenant's id;
  # `AlterneraWeb.DocsLive` fills it in when the page is shown.
  @tenant_placeholder "{tenant}"

  @doc "The sections of the guide, in reading order."
  @spec section_names() :: [String.t()]
  def section_names, do: @section_names

  @doc "The placeholder an `app:` link carries for the current tenant's id."
  @spec tenant_placeholder() :: String.t()
  def tenant_placeholder, do: @tenant_placeholder

  @doc """
  Reads, parses and renders the Markdown file at `path`. The slug is the
  file name without `.md`.
  """
  @spec build_page(Path.t()) :: Page.t()
  def build_page(path) do
    build(Path.basename(path, ".md"), File.read!(path),
      source: path,
      generated_allowed?: false
    )
  end

  @doc """
  Renders Markdown a generator produced (`AlterneraWeb.UserDocs.Generated`).
  Same rules as a file, except that the front matter may carry
  `generated: true`.
  """
  @spec build_page_from_string(String.t(), String.t()) :: Page.t()
  def build_page_from_string(slug, markdown) do
    build(slug, markdown,
      source: "generated page #{slug}",
      generated_allowed?: true
    )
  end

  @doc """
  Renders the page a plugin brought (`AlterneraWeb.UserDocs.PluginPages`).
  Same rules as a file.
  """
  @spec build_plugin_page(String.t(), String.t()) :: Page.t()
  def build_plugin_page(slug, markdown) do
    build(slug, markdown,
      source: "plugin page #{slug}",
      generated_allowed?: false
    )
  end

  defp build(slug, content, opts) do
    source = Keyword.fetch!(opts, :source)
    {meta, body} = split_front_matter(source, content)
    {verified, licensed, generated} = validate_front_matter(source, meta, opts)

    {:ok, ast, _messages} = EarmarkParser.as_ast(body, gfm_tables: true, breaks: false)

    ctx = %{source: source}
    {rendered, {toc, _mermaid_count}} = walk(ast, {[], 0}, ctx)
    toc = toc |> Enum.reverse() |> gate_nested()
    gated_ids = for {_level, id, _text, true} <- toc, into: MapSet.new(), do: id
    check_link_forms!(source, body)
    chunks = markdown_chunks(source, body, toc)

    %Page{
      slug: slug,
      title: meta["title"],
      section: meta["section"],
      order: meta["order"],
      summary: meta["summary"],
      verified: verified,
      licensed: licensed,
      generated: generated,
      html: Html.to_html(rendered),
      free_html: free_html(rendered, gated_ids, licensed),
      toc: toc,
      sections: search_entries(slug, meta["title"], ast),
      chunks: chunks
    }
  end

  # ── Markdown chunks ──────────────────────────────────────────────────

  # The page's Markdown cut at every h2/h3 line, for the MCP tools that
  # read the guide (`Alternera.Mcp.UserGuideTools`): the text before
  # the first heading, then one chunk per heading up to the next h2/h3.
  # A `#` line inside a fenced code block is a shell comment, not a
  # heading, so fences are tracked: a fence closes only on the character
  # that opened it, at least as long, at any indent (a fence inside a list
  # item is indented). Ids and the gated flag come from the toc, zipped in
  # document order, so a chunk's anchor is the heading id /docs links to.
  # Each pair is checked, level and text, so a heading the line scan and
  # EarmarkParser read differently fails the build rather than shift every
  # later section onto the wrong anchor.
  defp markdown_chunks(source, body, toc) do
    {chunks, current, _fence} =
      body
      |> String.split("\n")
      |> Enum.reduce({[], {nil, []}, nil}, &chunk_line/2)

    [{nil, intro} | headed] = Enum.reverse([current | chunks])

    if length(headed) != length(toc) do
      raise ArgumentError,
            "#{source}: found #{length(headed)} h2/h3 lines but EarmarkParser found " <>
              "#{length(toc)} headings; write headings as `## Text` at the start of a line"
    end

    first = %{anchor: nil, level: 1, heading: nil, gated?: false, markdown: chunk_text(intro)}

    rest =
      Enum.zip_with(headed, toc, fn {{line_level, line_text}, lines}, {level, id, text, gated?} ->
        check_chunk_heading!(source, {line_level, line_text}, {level, text})
        %{anchor: id, level: level, heading: text, gated?: gated?, markdown: chunk_text(lines)}
      end)

    [first | rest]
  end

  # One line of `markdown_chunks/3`'s scan: `{done, {heading, lines},
  # fence}`, the chunks closed so far, the open one, and the fence the line
  # is inside of (nil outside one).
  defp chunk_line(line, {done, {heading, lines} = current, fence}) do
    case {fence, Regex.run(~r/\A\s*(`{3,}|~{3,})(.*)\z/, line)} do
      {nil, [_, marks, _info]} ->
        {done, {heading, [line | lines]}, marks}

      {open, [_, marks, rest]} when is_binary(open) ->
        closes? =
          String.first(marks) == String.first(open) and
            byte_size(marks) >= byte_size(open) and String.trim(rest) == ""

        {done, {heading, [line | lines]}, if(closes?, do: nil, else: open)}

      {nil, nil} ->
        case Regex.run(~r/\A(\#{2,3})\s+(.*?)\s*\z/, line) do
          [_, hashes, text] -> {[current | done], {{byte_size(hashes), text}, [line]}, nil}
          nil -> {done, {heading, [line | lines]}, nil}
        end

      {open, nil} ->
        {done, {heading, [line | lines]}, open}
    end
  end

  defp check_chunk_heading!(source, {line_level, line_text}, {level, text}) do
    line_text = String.replace(line_text, ~r/\s*\[pro\]\z/i, "")

    unless line_level == level and slugify(line_text) == slugify(text) do
      raise ArgumentError,
            "#{source}: the heading line #{inspect(line_text)} does not match EarmarkParser's " <>
              "heading #{inspect(text)}; a `#` line in a code block the line scan misread, " <>
              "or a heading not written as `## Text`"
    end
  end

  # The Free edition's Markdown is unlinked by a pattern over inline links
  # (unlink_gated_markdown/4), so a link to another page of the guide
  # (`page.md`) or to a heading (`#anchor`) is written in that one form: a
  # reference-style definition, a link title or an angle-bracketed target
  # would carry a link the pattern cannot see. Links elsewhere (app:, other
  # sites) are never unlinked and may use any form.
  @guide_target ~S"(?:[a-z0-9_-]+\.md(?:#[^)\s>]*)?|#[^)\s>]+)"

  defp check_link_forms!(source, body) do
    forms = [
      {~r/^ {0,3}\[[^\]\n]+\]:\s*<?#{@guide_target}/m, "a reference-style link definition"},
      {~r/\]\(<#{@guide_target}>/, "a link target in angle brackets"},
      {~r/\]\(#{@guide_target}\s+["'(]/, "a link title"}
    ]

    for {pattern, form} <- forms, match = Regex.run(pattern, body) do
      raise ArgumentError,
            "#{source}: #{form} (#{inspect(hd(match))}) is not supported in the user guide; " <>
              "write links inline as [text](target)"
    end

    :ok
  end

  defp chunk_text(reversed_lines),
    do: reversed_lines |> Enum.reverse() |> Enum.join("\n") |> String.trim()

  # ── gated sections ───────────────────────────────────────────────────

  # A `[pro]` heading gates everything up to the next heading of the same
  # or a higher level, so an h3 under a gated h2 is gated too although it
  # carries no marker of its own. Both the toc and the search entries are
  # built in document order, so one pass with the open gate's level does it.
  defp gate_nested(entries) do
    {entries, _gate} =
      Enum.map_reduce(entries, nil, fn {level, id, text, marked?}, gate ->
        gate = if gate && level <= gate, do: nil, else: gate
        gate = if marked?, do: level, else: gate
        {{level, id, text, gate != nil}, gate}
      end)

    entries
  end

  # The Free edition's rendering: the top-level nodes minus every gated
  # heading and the nodes that follow it up to the next heading that is not
  # gated. Headings are top-level nodes in Markdown, so this is a flat
  # pass. A page that is gated as a whole is never shown there, and a page
  # without a gated section renders the same in both editions.
  defp free_html(rendered, gated_ids, nil = _licensed) do
    if MapSet.size(gated_ids) == 0 do
      nil
    else
      {kept, _hidden?} =
        Enum.reduce(rendered, {[], false}, fn
          {tag, [{"id", id} | _], _, _} = node, {kept, _hidden?} when tag in ~w(h2 h3) ->
            if MapSet.member?(gated_ids, id), do: {kept, true}, else: {[node | kept], false}

          _node, {kept, true} ->
            {kept, true}

          node, {kept, false} ->
            {[node | kept], false}
        end)

      kept |> Enum.reverse() |> Html.to_html()
    end
  end

  defp free_html(_rendered, _gated_ids, _licensed), do: nil

  @doc """
  Unlinks, in the page's Free-edition rendering, every link whose target
  the Free edition hides: `gated_hrefs` are `/docs/slug#anchor` links into
  gated sections of any page, `gated_slugs` the pages gated as a whole,
  and a same-page `#anchor` link to one of the page's own gated sections
  goes too. The link's text stays. Called from `AlterneraWeb.UserDocs` once
  every page is built, since the targets span the whole guide. A page with
  no such link keeps `free_html` as it was.
  """
  @spec unlink_gated(Page.t(), [String.t()], [String.t()]) :: Page.t()
  def unlink_gated(%Page{licensed: licensed} = page, _slugs, _hrefs) when not is_nil(licensed),
    do: page

  def unlink_gated(%Page{} = page, gated_slugs, gated_hrefs) do
    case for({_level, id, _text, true} <- page.toc, do: "#" <> id) do
      [] when gated_slugs == [] and gated_hrefs == [] -> page
      own_anchors -> unlink_gated(page, gated_slugs, gated_hrefs, own_anchors)
    end
  end

  defp unlink_gated(page, gated_slugs, gated_hrefs, own_anchors) do
    targets =
      Enum.map(gated_slugs, &(Regex.escape("/docs/#{&1}") <> ~S|(?:#[^"]*)?|)) ++
        Enum.map(gated_hrefs ++ own_anchors, &Regex.escape/1)

    pattern = ~r|<a href="(?:#{Enum.join(targets, "|")})"[^>]*>(.*?)</a>|s
    html = page.free_html || page.html
    unlinked = Regex.replace(pattern, html, "\\1")
    page = if unlinked == page.html, do: page, else: %{page | free_html: unlinked}

    free_chunks = unlink_gated_markdown(page.chunks, gated_slugs, gated_hrefs, own_anchors)
    %{page | free_chunks: free_chunks}
  end

  # The same for the Markdown the MCP tools return: `[text](slug.md)`,
  # `[text](slug.md#anchor)` or, on the page itself, `[text](#anchor)` to a
  # hidden page or section becomes `text`. Only the chunks that changed are
  # kept, by anchor (`Page.chunks/2` lays them over `chunks`), so a page with
  # one such link does not carry its whole Markdown twice; `nil` when nothing
  # changed, as with `free_html`. Link text may hold one level of brackets.
  defp unlink_gated_markdown(chunks, gated_slugs, gated_hrefs, own_anchors) do
    targets =
      Enum.map(gated_slugs, &(Regex.escape("#{&1}.md") <> "(?:#[^)]*)?")) ++
        Enum.map(gated_hrefs, fn "/docs/" <> href ->
          [slug, anchor] = String.split(href, "#", parts: 2)
          Regex.escape("#{slug}.md##{anchor}")
        end) ++ Enum.map(own_anchors, &Regex.escape/1)

    pattern = ~r/\[((?:[^\[\]]|\[[^\[\]]*\])*)\]\((?:#{Enum.join(targets, "|")})\)/

    changed =
      for chunk <- chunks,
          unlinked = Regex.replace(pattern, chunk.markdown, "\\1"),
          unlinked != chunk.markdown,
          into: %{},
          do: {chunk.anchor, unlinked}

    if changed == %{}, do: nil, else: changed
  end

  # ── front matter ─────────────────────────────────────────────────────

  defp validate_front_matter(source, meta, opts) do
    validate_required!(source, meta)
    validate_section!(source, meta)
    generated = validate_generated!(source, meta, Keyword.fetch!(opts, :generated_allowed?))
    verified = validate_verified!(source, meta, generated)
    licensed = validate_licensed!(source, meta)
    {verified, licensed, generated}
  end

  defp validate_required!(source, meta) do
    for key <- @required_keys, not Map.has_key?(meta, key) do
      raise ArgumentError, "#{source}: front matter needs `#{key}`"
    end

    unless is_integer(meta["order"]) do
      raise ArgumentError, "#{source}: `order` must be an integer, got #{inspect(meta["order"])}"
    end
  end

  defp validate_section!(source, meta) do
    unless meta["section"] in @section_names do
      raise ArgumentError,
            "#{source}: unknown section #{inspect(meta["section"])}; " <>
              "use one of #{inspect(@section_names)}"
    end
  end

  defp validate_generated!(source, meta, allowed?) do
    case Map.fetch(meta, "generated") do
      :error ->
        false

      {:ok, true} when allowed? ->
        true

      {:ok, true} ->
        raise ArgumentError,
              "#{source}: `generated` is reserved for the generators in " <>
                "AlterneraWeb.UserDocs.Generated; a written page cannot set it"

      {:ok, other} ->
        raise ArgumentError, "#{source}: `generated` must be true, got #{inspect(other)}"
    end
  end

  defp validate_verified!(source, meta, generated) do
    case {generated, Map.fetch(meta, "verified")} do
      {true, {:ok, _}} ->
        raise ArgumentError,
              "#{source}: a generated page carries no `verified` marker (it is always current)"

      {true, :error} ->
        nil

      {false, :error} ->
        raise ArgumentError,
              "#{source}: front matter needs `verified` (the release the page was checked against, e.g. \"0.1.0\")"

      {false, {:ok, value}} ->
        parse_version!(source, to_string(value))
    end
  end

  defp parse_version!(source, value) do
    case Version.parse(value) do
      {:ok, _} ->
        value

      :error ->
        raise ArgumentError,
              "#{source}: `verified` must be a release version, got #{inspect(value)}"
    end
  end

  defp validate_licensed!(source, meta) do
    case Map.fetch(meta, "licensed") do
      :error ->
        nil

      {:ok, value} ->
        value = to_string(value)

        Enum.find(Licensing.features(), &(Atom.to_string(&1) == value)) ||
          raise ArgumentError,
                "#{source}: `licensed: #{value}` names no licensing feature; " <>
                  "known: #{Enum.map_join(Licensing.features(), ", ", &Atom.to_string/1)}"
    end
  end

  defp split_front_matter(source, content) do
    case String.split(content, ~r/\A---\s*\n(.*?)\n---\s*\n/s, parts: 2, include_captures: true) do
      ["", fence, body] ->
        [_, yaml] = Regex.run(~r/\A---\s*\n(.*?)\n---\s*\n/s, fence)
        {YamlElixir.read_from_string!(yaml), body}

      _ ->
        raise ArgumentError, "#{source}: missing front matter block"
    end
  end

  # ── rendering walk ───────────────────────────────────────────────────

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
  # transform_node/3 (the highlighted pre) is final.
  defp walk(nodes, acc, ctx) when is_list(nodes),
    do: Enum.map_reduce(nodes, acc, &walk_node(&1, &2, ctx))

  defp walk_node(text, acc, _ctx) when is_binary(text), do: {text, acc}
  defp walk_node({:comment, _, _, _} = comment, acc, _ctx), do: {comment, acc}

  defp walk_node({tag, atts, children, meta}, acc, ctx) do
    {children, acc} = walk(children, acc, ctx)
    transform_node({tag, atts, children, meta}, acc, ctx)
  end

  # Fenced code: highlight known languages, hand mermaid to the browser.
  defp transform_node({"pre", _, [{"code", atts, [source], _}], _}, {toc, n}, ctx) do
    lang = atts |> List.keyfind("class", 0, {"class", nil}) |> elem(1)

    case {lang, Map.fetch(@lexers, lang || "")} do
      {"mermaid", _} ->
        check_mermaid!(ctx, source)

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

  # Headings: stable ids for deep links, collected into the table of
  # contents. A trailing `[pro]` marks a gated section: it becomes a badge
  # and is dropped from the id and the toc text. A repeated heading gets
  # GitHub's `-1`, `-2` suffix (unique_id/2), so every section has its own
  # anchor.
  defp transform_node({tag, atts, children, meta}, {toc, n}, _ctx) when tag in ~w(h2 h3) do
    {children, text, pro?} = strip_pro_marker(children)
    id = unique_id(slugify(text), Enum.map(toc, &elem(&1, 1)))
    level = if tag == "h2", do: 2, else: 3

    children =
      if pro?,
        do: children ++ [{"span", [{"class", "docs-pro-badge"}], ["Pro"], %{}}],
        else: children

    {{tag, [{"id", id} | atts], children, meta}, {[{level, id, text, pro?} | toc], n}}
  end

  # Cross-page links stay relative in the Markdown so GitHub renders them
  # too. An `app:` link points into the application; see rewrite_href/2.
  defp transform_node({"a", atts, children, meta}, acc, ctx) do
    {href, other_atts} =
      case List.keytake(atts, "href", 0) do
        {{"href", href}, rest} -> {href, rest}
        nil -> {nil, atts}
      end

    atts =
      case href && rewrite_href(href, ctx) do
        nil -> atts
        {:page, href} -> [{"href", href} | other_atts]
        {:app, href} -> app_link_atts(href) ++ other_atts
      end

    {{"a", atts, children, meta}, acc}
  end

  # The guide carries no images: a screenshot goes stale, and the reader is
  # already in the application, so a page links to the screen instead.
  defp transform_node({"img", atts, _children, _meta}, _acc, ctx) do
    src = atts |> List.keyfind("src", 0, {"src", ""}) |> elem(1)

    raise ArgumentError,
          "#{ctx.source}: images are not allowed in the user guide (found #{inspect(src)}); " <>
            "link to the screen with an app: link instead, see docs/user/README.md"
  end

  defp transform_node(node, acc, _ctx), do: {node, acc}

  @doc """
  Whether a Mermaid source is of a diagram type the docs bundle is
  budgeted for (`@mermaid_keywords`): its first line that is not blank or
  a `%%` comment starts with one. `AlterneraWeb.Markdown` draws only these
  in the app's own Markdown, and shows any other as code.
  """
  @spec budgeted_mermaid?(String.t()) :: boolean()
  def budgeted_mermaid?(source), do: mermaid_keyword(source) in @mermaid_keywords

  defp mermaid_keyword(source) do
    source
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "%%")))
    |> List.first("")
    |> String.split(~r/[\s;]/, parts: 2)
    |> hd()
  end

  defp check_mermaid!(ctx, source) do
    keyword = mermaid_keyword(source)

    unless keyword in @mermaid_keywords do
      raise ArgumentError,
            "#{ctx.source}: mermaid diagram type #{inspect(keyword)} is not budgeted; " <>
              "allowed: #{Enum.join(@mermaid_keywords, ", ")} (see scripts/check_docs_bundle_size.sh)"
    end
  end

  @doc """
  The files the guide is compiled from: the Markdown pages in `docs_dir`
  (without `README.md`, the authoring guide for that directory), sorted.

  `AlterneraWeb.UserDocs.Written` compiles from this and compares it again in
  `__mix_recompile__?/0`, so both must come from one function.
  """
  @spec discover_files(Path.t()) :: [Path.t()]
  def discover_files(docs_dir) do
    Path.join(docs_dir, "*.md")
    |> Path.wildcard()
    |> Enum.reject(&(Path.basename(&1) == "README.md"))
    |> Enum.sort()
  end

  # `other-page.md#x` → `/docs/other-page#x`; `app:/monitor?monitor_tab=http`
  # → an in-app link (`/monitor?monitor_tab=http`, navigated live). `{tenant}`
  # is allowed in an app: link only; the page is compiled to literals, so
  # DocsLive substitutes the reader's tenant when it shows the page.
  # `test/alternera_web/user_docs_app_links_test.exs` checks every
  # app: link against the router and the tab ids the target accepts.
  defp rewrite_href("app:" <> path, ctx) do
    unless String.starts_with?(path, "/") do
      raise ArgumentError,
            "#{ctx.source}: an app: link must be an absolute path, got #{inspect("app:" <> path)}"
    end

    {:app, path}
  end

  defp rewrite_href(href, ctx) do
    if String.contains?(href, @tenant_placeholder) do
      raise ArgumentError,
            "#{ctx.source}: #{@tenant_placeholder} is only resolved in app: links, got #{inspect(href)}"
    end

    case Regex.run(~r/\A([a-z0-9_-]+)\.md(#.*)?\z/, href) do
      [_, slug] -> {:page, "/docs/#{slug}"}
      [_, slug, anchor] -> {:page, "/docs/#{slug}#{anchor}"}
      nil -> nil
    end
  end

  # /docs and every page an app: link may target share one live_session
  # (`:authenticated_routes` in the router), so the link is navigated live
  # instead of reloading the page. The class draws the "opens in the
  # application" arrow (app.css), so a jump into the app reads differently
  # from a link to another page of the guide. The attribute order is fixed:
  # DocsLive finds app links by `href="…" data-phx-link="redirect"`.
  defp app_link_atts(href) do
    [
      {"href", href},
      {"data-phx-link", "redirect"},
      {"data-phx-link-state", "push"},
      {"class", "docs-app-link"}
    ]
  end

  # `## Heading [pro]` → children without the marker, the clean text, true.
  defp strip_pro_marker(children) do
    text = ast_text(children)

    case Regex.run(~r/\A(.*?)\s*\[pro\]\s*\z/is, text) do
      [_, clean] ->
        {strip_last_text(children), String.trim(clean), true}

      nil ->
        {children, text, false}
    end
  end

  defp strip_last_text(children) do
    children
    |> Enum.reverse()
    |> then(fn
      [last | rest] when is_binary(last) ->
        [String.replace(last, ~r/\s*\[pro\]\s*\z/i, "") | rest]

      other ->
        other
    end)
    |> Enum.reverse()
  end

  defp ast_text(children) when is_list(children) do
    Enum.map_join(children, "", fn
      text when is_binary(text) -> text
      {_tag, _atts, inner, _meta} -> ast_text(inner)
      _ -> ""
    end)
  end

  @doc """
  GitHub's heading-id rules, so `page.md#anchor` links resolve the same way
  on GitHub and in the app: lowercase, drop everything that is not a
  letter, digit, space, hyphen or underscore, then spaces become hyphens
  (runs are NOT collapsed: "a / b" is `a--b` on GitHub too).
  """
  @spec slugify(String.t()) :: String.t()
  def slugify(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}\s_-]/u, "")
    |> String.trim()
    |> String.replace(~r/\s/, "-")
  end

  # GitHub's rule for a repeated heading: the second `test` is `test-1`, the
  # third `test-2`. The toc and the search entries both call this in
  # document order, so they agree.
  defp unique_id(id, taken) do
    if id in taken do
      Stream.iterate(1, &(&1 + 1))
      |> Stream.map(&"#{id}-#{&1}")
      |> Enum.find(&(&1 not in taken))
    else
      id
    end
  end

  # ── search entries ───────────────────────────────────────────────────

  # One entry for the page (the text before the first heading) and one per
  # h2/h3, each carrying the plain text up to the next heading — prose,
  # list items, table cells and code alike. Walks the ORIGINAL ast, so
  # highlighted code is still text here.
  defp search_entries(slug, title, ast) do
    first = %{slug: slug, anchor: nil, title: title, heading: nil, text: [], pro?: false}

    {current, done, _gate} =
      Enum.reduce(ast, {first, [], nil}, fn
        {tag, _atts, children, _meta}, {current, done, gate} when tag in ~w(h2 h3) ->
          {_children, text, marked?} = strip_pro_marker(children)
          level = if tag == "h2", do: 2, else: 3
          # Same rule as gate_nested/1: an h3 under a gated h2 is gated.
          gate = if gate && level <= gate, do: nil, else: gate
          gate = if marked?, do: level, else: gate

          taken = for entry <- [current | done], entry.anchor, do: entry.anchor

          entry = %{
            slug: slug,
            anchor: unique_id(slugify(text), taken),
            title: title,
            heading: text,
            text: [],
            pro?: gate != nil
          }

          {entry, [current | done], gate}

        node, {current, done, gate} ->
          {%{current | text: [plain_text(node) | current.text]}, done, gate}
      end)

    [current | done]
    |> Enum.reverse()
    |> Enum.map(fn entry ->
      text =
        entry.text
        |> Enum.reverse()
        |> Enum.join(" ")
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()

      %{entry | text: text}
    end)
  end

  @inline_tags ~w(code em strong a span b i del kbd)

  # Inline nodes run into their neighbours ("port `8888`;" stays "port
  # 8888;"); block nodes (paragraphs, list items, table cells) are padded so
  # two cells never fuse into one word.
  defp plain_text(text) when is_binary(text), do: text
  defp plain_text({:comment, _, _, _}), do: ""

  defp plain_text({tag, _atts, children, _meta}) when tag in @inline_tags,
    do: Enum.map_join(children, "", &plain_text/1)

  defp plain_text({_tag, _atts, children, _meta}),
    do: " " <> Enum.map_join(children, "", &plain_text/1) <> " "

  defp plain_text(_), do: ""
end
