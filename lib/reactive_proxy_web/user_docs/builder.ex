defmodule ReactiveProxyWeb.UserDocs.Builder do
  @moduledoc """
  Renders one page of the user guide — a `docs/user/*.md` file or the
  Markdown a generator emits — into a `ReactiveProxyWeb.UserDocs.Page`.

  Runs at compile time, called from the body of `ReactiveProxyWeb.UserDocs`
  (which is why it is a separate module: a module cannot call its own
  functions while it is being defined). See that module for the rendering
  conventions this implements, and
  `specs/039-user-guide-full/contracts/front-matter.md` for the front
  matter rules. Every rule is enforced here with an `ArgumentError` naming
  the page and the offending key, so a broken page fails `mix compile`.
  """

  alias Makeup.Lexers.{ElixirLexer, JsonLexer}
  alias ReactiveProxy.Licensing
  alias ReactiveProxyWeb.UserDocs.{Page, ShellLexer}

  @lexers %{
    "elixir" => ElixirLexer,
    "iex" => ElixirLexer,
    "json" => JsonLexer,
    "bash" => ShellLexer,
    "sh" => ShellLexer,
    "shell" => ShellLexer
  }

  # The sections of the guide, in reading order. A page naming any other
  # section fails to build.
  @section_names [
    "Basics",
    "Traffic control",
    "Testing",
    "Tenant administration",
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

  @default_images_dir Path.expand("../../../docs/user/images", __DIR__)

  @doc "The sections of the guide, in reading order."
  @spec section_names() :: [String.t()]
  def section_names, do: @section_names

  @doc "Diagram types a ```` ```mermaid ```` block may open with."
  @spec mermaid_keywords() :: [String.t()]
  def mermaid_keywords, do: @mermaid_keywords

  @doc """
  Reads, parses and renders the Markdown file at `path`. The slug is the
  file name without `.md`; images resolve against `images/` next to it.
  """
  @spec build_page(Path.t()) :: Page.t()
  def build_page(path) do
    build(Path.basename(path, ".md"), File.read!(path),
      source: path,
      images_dir: Path.join(Path.dirname(path), "images"),
      generated_allowed?: false
    )
  end

  @doc """
  Renders Markdown a generator produced (`ReactiveProxyWeb.UserDocs.Generated`).
  Same rules as a file, except that the front matter may carry
  `generated: true`. Images resolve against `docs/user/images`.
  """
  @spec build_page_from_string(String.t(), String.t()) :: Page.t()
  def build_page_from_string(slug, markdown) do
    build(slug, markdown,
      source: "generated page #{slug}",
      images_dir: @default_images_dir,
      generated_allowed?: true
    )
  end

  defp build(slug, content, opts) do
    source = Keyword.fetch!(opts, :source)
    {meta, body} = split_front_matter(source, content)
    {verified, licensed, generated} = validate_front_matter(source, meta, opts)

    {:ok, ast, _messages} = Earmark.as_ast(body, gfm_tables: true, breaks: false)

    # Earmark.Transform.map_ast_with/4 keeps a replaced node's ORIGINAL
    # children, so a node cannot be restructured through it; walk ourselves.
    ctx = %{source: source, images_dir: Keyword.fetch!(opts, :images_dir)}
    {rendered, {toc, _mermaid_count}} = walk(ast, {[], 0}, ctx)
    toc = Enum.reverse(toc)

    %Page{
      slug: slug,
      title: meta["title"],
      section: meta["section"],
      order: meta["order"],
      summary: meta["summary"],
      verified: verified,
      licensed: licensed,
      generated: generated,
      html: Earmark.Transform.transform(rendered),
      toc: toc,
      sections: search_entries(slug, meta["title"], ast)
    }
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
                "ReactiveProxyWeb.UserDocs.Generated; a written page cannot set it"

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
  # transform_node/3 (the screenshot span, the highlighted pre) is final.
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
  # and is dropped from the id and the toc text.
  defp transform_node({tag, atts, children, meta}, {toc, n}, _ctx) when tag in ~w(h2 h3) do
    {children, text, pro?} = strip_pro_marker(children)
    id = slugify(text)
    level = if tag == "h2", do: 2, else: 3

    # verbatim: Earmark pads a normal inline node with newlines and spaces.
    children =
      if pro?,
        do: children ++ [{"span", [{"class", "docs-pro-badge"}], ["Pro"], %{verbatim: true}}],
        else: children

    {{tag, [{"id", id} | atts], children, meta}, {[{level, id, text, pro?} | toc], n}}
  end

  # Cross-page links stay relative in the Markdown so GitHub renders them too.
  defp transform_node({"a", atts, children, meta}, acc, _ctx) do
    atts =
      Enum.map(atts, fn
        {"href", href} -> {"href", rewrite_href(href)}
        other -> other
      end)

    {{"a", atts, children, meta}, acc}
  end

  # Images live in docs/user/images and are written relatively so GitHub
  # shows them; the app serves the same files under /images/docs. A
  # `foo-light.<ext>` image implies `foo-dark.<ext>`, and both are emitted
  # inside a `.docs-shot` span for the CSS to pick from. The GitHub-only
  # `#gh-light-mode-only` / `#gh-dark-mode-only` suffixes are stripped, and
  # a dark-only image is dropped outright: its light twin already carries it.
  defp transform_node({"img", atts, [], meta}, acc, ctx) do
    src = atts |> List.keyfind("src", 0, {"src", ""}) |> elem(1)

    case String.split(src, "#", parts: 2) do
      [_dark, "gh-dark-mode-only"] ->
        {"", acc}

      [src | _suffix] ->
        case Regex.run(~r/\A(.*)-light(\.[a-z0-9]+)\z/i, src) do
          [_, base, ext] ->
            dark_src = base <> "-dark" <> ext
            check_dark_twin!(ctx, src, dark_src)
            atts = List.keystore(atts, "src", 0, {"src", rewrite_image_src(src)})
            light = {"img", [{"data-shot", "light"} | atts], [], meta}
            dark_atts = List.keyreplace(atts, "src", 0, {"src", rewrite_image_src(dark_src)})
            dark = {"img", [{"data-shot", "dark"} | dark_atts], [], meta}
            {{"span", [{"class", "docs-shot"}], [light, dark], %{}}, acc}

          nil ->
            atts = List.keystore(atts, "src", 0, {"src", rewrite_image_src(src)})
            {{"img", atts, [], meta}, acc}
        end
    end
  end

  defp transform_node(node, acc, _ctx), do: {node, acc}

  defp check_mermaid!(ctx, source) do
    keyword =
      source
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "%%")))
      |> List.first("")
      |> String.split(~r/[\s;]/, parts: 2)
      |> hd()

    unless keyword in @mermaid_keywords do
      raise ArgumentError,
            "#{ctx.source}: mermaid diagram type #{inspect(keyword)} is not budgeted; " <>
              "allowed: #{Enum.join(@mermaid_keywords, ", ")} (see scripts/check_docs_bundle_size.sh)"
    end
  end

  # A half-captured pair is a real error; an absent one is not.
  # `docs/user/images/` is not in version control (the captures are a
  # maintainer artefact — see `.gitignore` and `scripts/docs_screenshots/`),
  # so a clone builds the guide with no images at all and must not fail for
  # it. Keying on the light twin's own presence draws the line exactly
  # there: nothing captured, nothing to check.
  defp check_dark_twin!(ctx, "images/" <> light_name = light_src, "images/" <> dark_name) do
    light_path = Path.join(ctx.images_dir, light_name)
    dark_path = Path.join(ctx.images_dir, dark_name)

    if File.exists?(light_path) and not File.exists?(dark_path) do
      raise ArgumentError,
            "#{ctx.source}: #{light_src} needs its dark twin images/#{dark_name}, " <>
              "but #{dark_path} does not exist"
    end
  end

  defp check_dark_twin!(_ctx, _light_src, _dark_src), do: :ok

  @doc """
  The files the guide is compiled from: the Markdown pages in `docs_dir`
  (without `README.md`, the authoring guide for that directory) and every
  file in its `images/` directory, each list sorted.

  `ReactiveProxyWeb.UserDocs` compiles from this and compares it again in
  `__mix_recompile__?/0`, so both must come from one function.
  """
  @spec discover_files(Path.t()) :: %{pages: [Path.t()], images: [Path.t()]}
  def discover_files(docs_dir) do
    pages =
      Path.join(docs_dir, "*.md")
      |> Path.wildcard()
      |> Enum.reject(&(Path.basename(&1) == "README.md"))
      |> Enum.sort()

    images = Path.join([docs_dir, "images", "*"]) |> Path.wildcard() |> Enum.sort()

    %{pages: pages, images: images}
  end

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

  # ── search entries ───────────────────────────────────────────────────

  # One entry for the page (the text before the first heading) and one per
  # h2/h3, each carrying the plain text up to the next heading — prose,
  # list items, table cells and code alike. Walks the ORIGINAL ast, so
  # highlighted code is still text here.
  defp search_entries(slug, title, ast) do
    first = %{slug: slug, anchor: nil, title: title, heading: nil, text: [], pro?: false}

    {current, done} =
      Enum.reduce(ast, {first, []}, fn
        {tag, _atts, children, _meta}, {current, done} when tag in ~w(h2 h3) ->
          {_children, text, pro?} = strip_pro_marker(children)

          entry = %{
            slug: slug,
            anchor: slugify(text),
            title: title,
            heading: text,
            text: [],
            pro?: pro?
          }

          {entry, [current | done]}

        node, {current, done} ->
          {%{current | text: [plain_text(node) | current.text]}, done}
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
