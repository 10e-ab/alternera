defmodule ReactiveProxyWeb.UserDocs do
  @moduledoc """
  The user guide, compiled into this module at build time.

  Every `docs/user/*.md` file is an `@external_resource`: EarmarkParser parses
  it, Makeup highlights its fenced code blocks and `UserDocs.Html` writes the
  HTML while `mix compile` runs, so
  the release carries the rendered HTML as literals in this module and needs
  neither the Markdown files nor the renderers at runtime. Editing a page
  recompiles the module. Four more pages are not files at all: the
  generators under `ReactiveProxyWeb.UserDocs.Generated` emit Markdown from
  the code (tenant settings, MCP tools, JSON:API routes, licensed features)
  and it goes through the same builder, so those pages cannot drift.

  Each file starts with a YAML front matter block:

      ---
      title: Getting started
      section: Basics
      order: 1
      summary: Point a client at the proxy and see the first exchange.
      verified: "0.1.0"
      licensed: reverse_proxy      # optional: the page describes a gated feature
      ---

  `section` is one of `section_names/0`; `verified` is the release the page
  was last checked against (`mix docs.verify_report` lists the pages that
  fall behind); `licensed` must name a `ReactiveProxy.Licensing` feature and
  renders the badge. The slug is the file name without `.md`. Rendering
  conventions (all enforced by `ReactiveProxyWeb.UserDocs.Builder`):

    * Fenced code blocks tagged `elixir`, `iex`, `json`, `bash`, `sh` or
      `shell` are highlighted by Makeup into `<pre class="highlight">` (the
      shell tags through `UserDocs.ShellLexer`, as Makeup has none); the two
      theme stylesheets come from `stylesheet/0`. Other languages render as
      plain `<pre><code>`.
    * A block tagged `mermaid` becomes a `<pre phx-hook="MermaidDiagram">`
      that the browser renders in the current theme. Only the diagram types
      in `Builder.mermaid_keywords/0` are allowed — the docs bundle is
      budgeted for those.
    * `h2`/`h3` headings get GitHub-style ids and are collected into
      `page.toc`. A heading ending in ` [pro]` describes a gated section: it
      renders a badge, and the marker is dropped from the id and the toc.
    * A link to `other-page.md#heading` is rewritten to `/docs/other-page#heading`.
    * Images live in `docs/user/images/` and are referenced relatively
      (`images/foo.png`) so GitHub shows them; at compile time they are
      copied to `priv/static/images/docs/` and the `src` is rewritten to
      that path. An image named `foo-light.<ext>` is emitted together with
      its `foo-dark.<ext>` sibling (which must exist) inside
      `<span class="docs-shot">`, and CSS shows the one matching the active
      theme. For GitHub, write both with its `#gh-light-mode-only` /
      `#gh-dark-mode-only` suffixes; the builder strips them and drops the
      dark-only entry.
    * Every page and every heading becomes a search entry
      (`search_index/0`), queried by `ReactiveProxyWeb.UserDocs.Search`.
  """

  alias ReactiveProxyWeb.UserDocs.{Builder, Generated, Page}

  @docs_dir Path.expand("../../docs/user", __DIR__)
  @discovered Builder.discover_files(@docs_dir)
  @paths @discovered.pages

  for path <- @paths, do: @external_resource(path)

  # Ship the images with the app: docs/ is not part of a release, so the
  # static tree gets a copy at compile time (gitignored; digested with the
  # rest of priv/static). A changed image recompiles this module.
  @image_paths @discovered.images

  for path <- @image_paths, do: @external_resource(path)

  @doc false
  # `@external_resource` recompiles this module when a listed file changes,
  # but a page or image added or removed afterwards is on no list, so /docs
  # and Help's compile-time topic check kept the old set until a forced
  # compile. Mix asks this before every compile.
  def __mix_recompile__?, do: Builder.discover_files(@docs_dir) != @discovered

  # The destination is a local, not an attribute: without images (they are
  # gitignored, so CI has none) the compiler drops this block and would
  # report an attribute that is set but never used.
  if @image_paths != [] do
    images_dest = Path.expand("../../priv/static" <> Builder.image_url_prefix(), __DIR__)
    File.mkdir_p!(images_dest)

    for path <- @image_paths do
      File.cp!(path, Path.join(images_dest, Path.basename(path)))
    end
  end

  @light_style :tango_style
  @dark_style :one_dark_style

  # The generators are called here, in the module body, so a change to a
  # settings attribute, a tool, a JSON:API route or a feature description
  # recompiles the generator, then this module, then Help.
  @generators [
    {"reference-settings", Generated.Settings},
    {"reference-mcp-tools", Generated.McpTools},
    {"reference-json-api", Generated.JsonApi},
    {"reference-licensing", Generated.Licensing}
  ]

  @section_order Builder.section_names() |> Enum.with_index() |> Map.new()

  @pages (Enum.map(@paths, &Builder.build_page/1) ++
            Enum.map(@generators, fn {slug, mod} ->
              Builder.build_page_from_string(slug, mod.markdown())
            end))
         |> Enum.sort_by(&{Map.fetch!(@section_order, &1.section), &1.order, &1.title})
  @slugs Enum.map(@pages, & &1.slug)

  duplicates = @slugs -- Enum.uniq(@slugs)
  if duplicates != [], do: raise(ArgumentError, "duplicate doc slugs: #{inspect(duplicates)}")

  @stylesheet Builder.stylesheet(@light_style, @dark_style)
  @search_index Enum.flat_map(@pages, & &1.sections)

  # ── read (runtime) ───────────────────────────────────────────────────

  @doc "Every page, ordered by section, then `order`, then title."
  @spec all() :: [Page.t()]
  def all, do: @pages

  @doc "The sections of the guide in reading order; see `sections/0`."
  @spec section_names() :: [String.t()]
  def section_names, do: Builder.section_names()

  @doc "Pages grouped by section, in reading order (empty sections omitted)."
  @spec sections() :: [{String.t(), [Page.t()]}]
  def sections do
    @pages
    |> Enum.group_by(& &1.section)
    |> Enum.sort_by(fn {section, _pages} -> Map.fetch!(@section_order, section) end)
  end

  @doc "Looks a page up by slug."
  @spec fetch(String.t()) :: {:ok, Page.t()} | :error
  def fetch(slug) do
    case Enum.find(@pages, &(&1.slug == slug)) do
      nil -> :error
      page -> {:ok, page}
    end
  end

  @doc "The first page in reading order; where `/docs` lands."
  @spec first() :: Page.t() | nil
  def first do
    case sections() do
      [{_section, [page | _]} | _] -> page
      [] -> nil
    end
  end

  @doc "One entry per page and per heading, for `ReactiveProxyWeb.UserDocs.Search`."
  @spec search_index() :: [Page.search_entry()]
  def search_index, do: @search_index

  @doc "The release this build is: `version:` in `mix.exs`."
  @spec app_version() :: String.t()
  def app_version, do: to_string(Application.spec(:reactive_proxy, :vsn))

  @doc """
  Written pages whose `verified` marker is older than `version` (default:
  `app_version/0`). Generated pages are never stale. `mix docs.verify_report`
  prints them before a release is tagged.
  """
  @spec stale_pages(String.t()) :: [Page.t()]
  def stale_pages(version \\ app_version()) do
    Enum.filter(@pages, fn page ->
      not page.generated and Version.compare(page.verified, version) == :lt
    end)
  end

  @doc """
  Makeup CSS for both themes: `#{inspect(@light_style)}` under `.highlight`,
  `#{inspect(@dark_style)}` under `[data-theme=dark] .highlight`.
  """
  @spec stylesheet() :: String.t()
  def stylesheet, do: @stylesheet
end
