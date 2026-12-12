defmodule AlterneraWeb.UserDocs do
  @moduledoc """
  The user guide, compiled into this module at build time.

  Every `docs/user/*.md` file is an `@external_resource` of
  `AlterneraWeb.UserDocs.Written`: EarmarkParser parses
  it, Makeup highlights its fenced code blocks and `UserDocs.Html` writes the
  HTML while `mix compile` runs, so
  the release carries the rendered HTML as literals in this module and needs
  neither the Markdown files nor the renderers at runtime. Editing a page
  recompiles the module. Five more pages are not files at all: the
  generators under `AlterneraWeb.UserDocs.Generated` emit Markdown from
  the code (tenant settings, MCP tools, JSON:API routes, licensed features,
  installed plugins)
  and it goes through the same builder, so those pages cannot drift. A
  plugin brings its own page (`UserDocs.PluginPages`), read from its module,
  and so does each resource package (`UserDocs.ResourcePages`): its written
  page, if any, with a reference generated from its resources.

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
  fall behind); `licensed` must name a `Alternera.Licensing` feature and
  renders the badge. The slug is the file name without `.md`. Rendering
  conventions (all enforced by `AlterneraWeb.UserDocs.Builder`):

    * Fenced code blocks tagged `elixir`, `iex`, `json`, `bash`, `sh` or
      `shell` are highlighted by Makeup into `<pre class="highlight">` (the
      shell tags through `UserDocs.ShellLexer`, as Makeup has none); the two
      theme stylesheets come from `stylesheet/0`. Other languages render as
      plain `<pre><code>`.
    * A block tagged `mermaid` becomes a `<pre phx-hook="MermaidDiagram">`
      that the browser renders in the current theme. Only the diagram types
      in `Builder`'s `@mermaid_keywords` are allowed — the docs bundle is
      budgeted for those.
    * `h2`/`h3` headings get GitHub-style ids and are collected into
      `page.toc`. A heading ending in ` [pro]` describes a gated section: it
      renders a badge, and the marker is dropped from the id and the toc.
      The Free edition (`edition/0`) does not show gated sections at all:
      each page carries a second rendering without them, with links into a
      gated section of any page, or to a page gated as a whole (`licensed`),
      unlinked to their text; see `AlterneraWeb.UserDocs.Page`. A
      `licensed` page is left out of the Free edition's navigation, search
      and routes altogether.
    * A link to `other-page.md#heading` is rewritten to `/docs/other-page#heading`.
    * A link to `app:/monitor?monitor_tab=http` points into the application:
      it is rewritten to `/monitor?monitor_tab=http`, navigated live
      (`data-phx-link`) and marked `class="docs-app-link"`, which the CSS
      draws with an arrow so it reads differently from a link to another
      page. `app:/tenants/{tenant}?tenants_tab=clients` carries a
      placeholder that `AlterneraWeb.DocsLive` replaces with the reader's
      current tenant when it shows the page, or renders as plain text when
      there is none. `test/alternera_web/user_docs_app_links_test.exs`
      resolves every such link against the router and the tab ids the target
      accepts, so a renamed route or tab fails CI. There are no images: the
      builder refuses an `![…]` (a screenshot goes stale; the reader is
      already in the application, so the page links to the screen instead).
    * Every page and every heading becomes a search entry
      (`search_index/0`), queried by `AlterneraWeb.UserDocs.Search`.
  """

  @behaviour Alternera.UserGuide

  alias Alternera.Licensing
  alias Alternera.Pipelines.StepKinds

  alias AlterneraWeb.UserDocs.{
    Builder,
    Generated,
    Page,
    PluginPages,
    ResourcePages,
    Search,
    Written
  }

  # Every token colour in xcode_style is at least 5:1 on its background;
  # tango's yellow (attribute names, flags) was 2.4:1.
  @light_style :xcode_style
  @dark_style :one_dark_style

  # The generators are called here, in the module body, so a change to a
  # settings attribute, a tool, a JSON:API route, a feature description or
  # a plugin's metadata recompiles the generator, then this module, then Help.
  # Through the generators this module depends on most of the proxy core, so
  # any core edit recompiles it; the written pages are rendered in
  # `UserDocs.Written`, which a core edit leaves alone, and only the five
  # generated pages and the guide-wide pass below run again.
  @generators [
    {"reference-settings", Generated.Settings},
    {"reference-mcp-tools", Generated.McpTools},
    {"reference-json-api", Generated.JsonApi},
    {"reference-licensing", Generated.Licensing},
    {"reference-plugins", Generated.Plugins}
  ]

  @section_order Builder.section_names() |> Enum.with_index() |> Map.new()

  @built (Written.pages() ++
            Enum.map(@generators, fn {slug, mod} ->
              Builder.build_page_from_string(slug, mod.markdown())
            end) ++
            PluginPages.pages(StepKinds.documented()) ++
            ResourcePages.pages(Alternera.Resources.Registry.domains()))
         |> Enum.sort_by(&{Map.fetch!(@section_order, &1.section), &1.order, &1.title})
  @slugs Enum.map(@built, & &1.slug)

  duplicates = @slugs -- Enum.uniq(@slugs)
  if duplicates != [], do: raise(ArgumentError, "duplicate doc slugs: #{inspect(duplicates)}")

  # What the Free edition hides, guide-wide, so a link to it from any page
  # can be unlinked in that page's Free-edition rendering.
  @gated_slugs for page <- @built, page.licensed != nil, do: page.slug
  @gated_hrefs for page <- @built,
                   page.licensed == nil,
                   {_level, id, _text, true} <- page.toc,
                   do: "/docs/#{page.slug}##{id}"
  @pages Enum.map(@built, &Builder.unlink_gated(&1, @gated_slugs, @gated_hrefs))

  @stylesheet Builder.stylesheet(@light_style, @dark_style)
  @search_index Enum.flat_map(@pages, & &1.sections)
  @free_search_index Enum.flat_map(@pages, &Page.sections(&1, :free))

  # ── read (runtime) ───────────────────────────────────────────────────

  @doc """
  Which rendering of the guide this installation shows: `:pro` in the
  licensable edition (`Alternera.Licensing.pro_edition?/0`), where every
  page and section is shown and the gated ones carry a badge, and `:free`
  otherwise, where the gated sections and pages are left out. Independent
  of whether a licence is installed: a licensable installation without a key
  still reads about what a key would turn on.
  """
  @impl true
  @spec edition() :: Page.edition()
  def edition, do: if(Licensing.pro_edition?(), do: :pro, else: :free)

  @doc "Every page, ordered by section, then `order`, then title."
  @spec all() :: [Page.t()]
  def all, do: @pages

  @doc """
  Pages grouped by section, in reading order (empty sections omitted). With
  an `edition`, only the pages that edition shows.
  """
  @impl true
  @spec sections(Page.edition()) :: [{String.t(), [Page.t()]}]
  def sections(edition \\ :pro) do
    @pages
    |> Enum.filter(&Page.visible?(&1, edition))
    |> Enum.group_by(& &1.section)
    |> Enum.sort_by(fn {section, _pages} -> Map.fetch!(@section_order, section) end)
  end

  @doc """
  The in-app path to resource `entry`'s section of its package's page
  (`UserDocs.ResourcePages`): the first heading of the resource's label,
  the package's own section on it when the written page has one, else its
  reference. Here rather than in `ResourcePages`, which this module builds
  from at compile time, so that the dependency runs one way.
  """
  @spec resource_path(Alternera.Resources.Registry.entry()) :: String.t()
  def resource_path(entry) do
    slug = ResourcePages.slug(entry.package_id)

    case fetch(slug) do
      {:ok, page} ->
        case Enum.find(page.toc, &(elem(&1, 2) == entry.label)) do
          {_level, id, _text, _gated} -> "/docs/#{slug}##{id}"
          nil -> "/docs/#{slug}"
        end

      :error ->
        "/docs/#{slug}"
    end
  end

  @doc "Looks a page up by slug, whichever edition would show it."
  @impl true
  @spec fetch(String.t()) :: {:ok, Page.t()} | :error
  def fetch(slug) do
    case Enum.find(@pages, &(&1.slug == slug)) do
      nil -> :error
      page -> {:ok, page}
    end
  end

  @doc "The first page in reading order; where `/docs` lands."
  @spec first(Page.edition()) :: Page.t() | nil
  def first(edition \\ :pro) do
    case sections(edition) do
      [{_section, [page | _]} | _] -> page
      [] -> nil
    end
  end

  @doc """
  One entry per page and per heading, for `AlterneraWeb.UserDocs.Search`.
  The Free edition's index leaves out the gated sections and pages.
  """
  @impl true
  @spec search_index(Page.edition()) :: [Page.search_entry()]
  def search_index(edition \\ :pro)
  def search_index(:pro), do: @search_index
  def search_index(:free), do: @free_search_index

  @doc "The slugs of the pages gated as a whole (`licensed:`), which the Free edition leaves out."
  @impl true
  @spec gated_slugs() :: [String.t()]
  def gated_slugs, do: @gated_slugs

  @impl true
  defdelegate chunks(page, edition), to: Page

  @impl true
  defdelegate visible?(page, edition), to: Page

  @impl true
  defdelegate search(query, opts), to: Search

  @impl true
  defdelegate slugify(text), to: Builder

  @impl true
  defdelegate tenant_placeholder(), to: Builder

  @doc "The release this build is: `version:` in `mix.exs`."
  @spec app_version() :: String.t()
  def app_version, do: to_string(Application.spec(:alternera, :vsn))

  @doc """
  Written pages whose `verified` marker is older than `version` (default:
  `app_version/0`). Generated pages are never stale, and neither is a page
  a package outside this project brings (`Page` `external`): that one
  follows its own package's releases. `mix docs.verify_report` prints them
  before a release is tagged.
  """
  @spec stale_pages(String.t()) :: [Page.t()]
  def stale_pages(version \\ app_version()) do
    Enum.filter(@pages, fn page ->
      not page.generated and not page.external and
        Version.compare(page.verified, version) == :lt
    end)
  end

  @doc """
  Makeup CSS for both themes: `#{inspect(@light_style)}` under `.highlight`,
  `#{inspect(@dark_style)}` under `[data-theme=dark] .highlight`.
  """
  @spec stylesheet() :: String.t()
  def stylesheet, do: @stylesheet
end
