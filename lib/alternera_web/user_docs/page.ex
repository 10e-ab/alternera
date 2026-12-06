defmodule AlterneraWeb.UserDocs.Page do
  @moduledoc """
  One rendered page of the user guide; see `AlterneraWeb.UserDocs`.

  A page has two renderings. `html` is the whole page, shown in the
  licensable edition (`Alternera.Licensing.pro_edition?/0`). `free_html`
  is what the Free edition shows: every gated section — a heading carrying
  the `[pro]` marker and everything under it up to the next heading of the
  same or a higher level — is dropped, and a link into a gated section of
  any page, or to a page that is gated as a whole (`licensed`), is unlinked
  to its text. It is `nil` when the two renderings are identical, so
  `html/2` is the accessor. A page with `licensed` set is not shown at all
  in the Free edition, so its `free_html` is never built.

  `chunks` is the page's Markdown, cut at every `h2`/`h3`, for the MCP
  tools that read the guide (`Alternera.Mcp.UserGuideTools`);
  `free_chunks` holds the chunks whose Markdown the Free edition changes,
  by anchor, with links to what that edition hides unlinked, or `nil` when
  there are none. `chunks/2` is the accessor, and
  it also drops the gated chunks for the Free edition.

  `external` is true for a page a package outside this project brings: a
  plugin or resource package taken from Hex or from a checkout elsewhere
  (`external_module?/1`). That page is re-read and its `verified` marker
  raised in the package's own repository, with the package's releases, so
  `UserDocs.stale_pages/1` leaves it out.
  """

  @enforce_keys [:slug, :title, :section, :order, :summary, :html, :toc, :sections, :chunks]
  defstruct @enforce_keys ++
              [
                verified: nil,
                licensed: nil,
                generated: false,
                external: false,
                free_html: nil,
                free_chunks: nil
              ]

  @typedoc "Which rendering of the guide a reader gets; see `AlterneraWeb.UserDocs.edition/0`."
  @type edition :: :pro | :free

  @typedoc """
  One searchable unit: the page itself (`anchor` and `heading` nil, `text`
  is what precedes the first heading) or one `h2`/`h3` section. `text` is
  plain text — prose, list items, table cells and code — for
  `AlterneraWeb.UserDocs.Search`. `pro?` is true inside a gated
  section: the heading carried the `[pro]` marker, or an `h2` above it did.
  """
  @type search_entry :: %{
          slug: String.t(),
          anchor: String.t() | nil,
          title: String.t(),
          heading: String.t() | nil,
          text: String.t(),
          pro?: boolean()
        }

  @typedoc """
  `{level, id, text, pro?}` — `pro?` when the heading carried the `[pro]`
  marker or sits under an `h2` that did, i.e. the Free edition hides it.
  """
  @type toc_entry :: {2 | 3, String.t(), String.t(), boolean()}

  @typedoc """
  A stretch of the page's Markdown: the text before the first heading
  (`anchor` and `heading` nil, `level` 1), or one `h2`/`h3` with its text up
  to the next `h2`/`h3`. `anchor` is the heading's id, as in `toc_entry`;
  `gated?` as `toc_entry`'s `pro?`. The heading line keeps its ` [pro]`
  marker, as written.
  """
  @type chunk :: %{
          anchor: String.t() | nil,
          level: 1 | 2 | 3,
          heading: String.t() | nil,
          gated?: boolean(),
          markdown: String.t()
        }

  @type t :: %__MODULE__{
          slug: String.t(),
          title: String.t(),
          section: String.t(),
          order: integer(),
          summary: String.t(),
          verified: String.t() | nil,
          licensed: atom() | nil,
          generated: boolean(),
          external: boolean(),
          html: String.t(),
          free_html: String.t() | nil,
          toc: [toc_entry()],
          sections: [search_entry()],
          chunks: [chunk()],
          free_chunks: %{(String.t() | nil) => String.t()} | nil
        }

  @doc """
  Whether `module` was compiled from outside this project: its source is
  under `deps/` or not under the project at all (a checkout a
  `ALTERNERA_*_PATH` names). Pages are built at compile time, so the
  project is the directory `mix compile` runs in.
  """
  @spec external_module?(module()) :: boolean()
  def external_module?(module) do
    source = module.module_info(:compile) |> Keyword.fetch!(:source) |> to_string()
    root = File.cwd!()

    not String.starts_with?(source, root <> "/") or
      String.starts_with?(source, Path.join(root, "deps") <> "/")
  end

  @doc "The page's HTML for `edition`."
  @spec html(t(), edition()) :: String.t()
  def html(%__MODULE__{} = page, :pro), do: page.html
  def html(%__MODULE__{} = page, :free), do: page.free_html || page.html

  @doc "The page's table of contents for `edition`: the Free edition leaves out the gated headings."
  @spec toc(t(), edition()) :: [toc_entry()]
  def toc(%__MODULE__{} = page, :pro), do: page.toc
  def toc(%__MODULE__{} = page, :free), do: Enum.reject(page.toc, &elem(&1, 3))

  @doc "The page's search entries for `edition`: the Free edition leaves out the gated sections."
  @spec sections(t(), edition()) :: [search_entry()]
  def sections(%__MODULE__{} = page, :pro), do: page.sections

  def sections(%__MODULE__{licensed: nil} = page, :free),
    do: Enum.reject(page.sections, & &1.pro?)

  def sections(%__MODULE__{}, :free), do: []

  @doc """
  The page's Markdown chunks for `edition`: the Free edition leaves out the
  gated ones and unlinks links to what it hides.
  """
  @spec chunks(t(), edition()) :: [chunk()]
  def chunks(%__MODULE__{} = page, :pro), do: page.chunks

  def chunks(%__MODULE__{licensed: nil} = page, :free) do
    overrides = page.free_chunks || %{}

    for chunk <- page.chunks, not chunk.gated? do
      case Map.fetch(overrides, chunk.anchor) do
        {:ok, markdown} -> %{chunk | markdown: markdown}
        :error -> chunk
      end
    end
  end

  def chunks(%__MODULE__{}, :free), do: []

  @doc "Whether `edition` shows the page at all: a `licensed` page is not part of the Free edition."
  @spec visible?(t(), edition()) :: boolean()
  def visible?(%__MODULE__{}, :pro), do: true
  def visible?(%__MODULE__{licensed: licensed}, :free), do: is_nil(licensed)
end
