defmodule ReactiveProxyWeb.UserDocs do
  @moduledoc """
  The user guide, compiled into this module at build time.

  Every `docs/user/*.md` file is an `@external_resource`: Earmark parses it
  and Makeup highlights its fenced code blocks while `mix compile` runs, so
  the release carries the rendered HTML as literals in this module and needs
  neither the Markdown files nor the renderers at runtime. Editing a page
  recompiles the module.

  Each file starts with a YAML front matter block:

      ---
      title: Getting started
      section: Basics
      order: 1
      summary: Point a client at the proxy and see the first exchange.
      ---

  The slug is the file name without `.md`. Rendering conventions:

    * Fenced code blocks tagged `elixir`, `iex` or `json` are
      highlighted by Makeup into `<pre class="highlight">`; the two theme
      stylesheets come from `stylesheet/0`. Other languages render as plain
      `<pre><code>`.
    * A block tagged `mermaid` becomes a `<pre phx-hook="MermaidDiagram">`
      that the browser renders in the current theme.
    * `h2`/`h3` headings get slug ids and are collected into `page.toc`.
    * A link to `other-page.md` is rewritten to `/docs/other-page`.
    * Images live in `docs/user/images/` and are referenced relatively
      (`images/foo.png`) so GitHub shows them; at compile time they are
      copied to `priv/static/images/docs/` and the `src` is rewritten to
      that path. An image named `foo-light.<ext>` is emitted together with
      its `foo-dark.<ext>` sibling inside `<span class="docs-shot">`, and
      CSS shows the one matching the active theme. For GitHub, write both
      with its `#gh-light-mode-only` / `#gh-dark-mode-only` suffixes; the
      builder strips them and drops the dark-only entry.
  """

  alias ReactiveProxyWeb.UserDocs.{Builder, Page}

  @docs_dir Path.expand("../../docs/user", __DIR__)
  @paths Path.wildcard(Path.join(@docs_dir, "*.md")) |> Enum.sort()

  for path <- @paths, do: @external_resource(path)

  # Ship the images with the app: docs/ is not part of a release, so the
  # static tree gets a copy at compile time (gitignored; digested with the
  # rest of priv/static). A changed image recompiles this module.
  @images_src Path.join(@docs_dir, "images")
  @images_dest Path.expand("../../priv/static" <> Builder.image_url_prefix(), __DIR__)
  @image_paths Path.wildcard(Path.join(@images_src, "*"))

  for path <- @image_paths, do: @external_resource(path)

  if @image_paths != [] do
    File.mkdir_p!(@images_dest)

    for path <- @image_paths do
      File.cp!(path, Path.join(@images_dest, Path.basename(path)))
    end
  end

  @light_style :tango_style
  @dark_style :one_dark_style

  @pages @paths
         |> Enum.map(&Builder.build_page/1)
         |> Enum.sort_by(&{&1.section, &1.order, &1.title})
  @slugs Enum.map(@pages, & &1.slug)

  duplicates = @slugs -- Enum.uniq(@slugs)
  if duplicates != [], do: raise(ArgumentError, "duplicate doc slugs: #{inspect(duplicates)}")

  @stylesheet Builder.stylesheet(@light_style, @dark_style)

  # ── read (runtime) ───────────────────────────────────────────────────

  @doc "Every page, ordered by section, then `order`, then title."
  @spec all() :: [Page.t()]
  def all, do: @pages

  @doc "Pages grouped by section, in reading order."
  @spec sections() :: [{String.t(), [Page.t()]}]
  def sections do
    @pages
    |> Enum.group_by(& &1.section)
    |> Enum.sort_by(fn {section, [first | _]} -> {first.order, section} end)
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

  @doc """
  Makeup CSS for both themes: `#{inspect(@light_style)}` under `.highlight`,
  `#{inspect(@dark_style)}` under `[data-theme=dark] .highlight`.
  """
  @spec stylesheet() :: String.t()
  def stylesheet, do: @stylesheet
end
