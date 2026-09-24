defmodule ReactiveProxyWeb.UserDocs.Page do
  @moduledoc """
  One rendered page of the user guide; see `ReactiveProxyWeb.UserDocs`.

  A page has two renderings. `html` is the whole page, shown in the
  licensable edition (`ReactiveProxy.Licensing.pro_edition?/0`). `free_html`
  is what the Free edition shows: every gated section — a heading carrying
  the `[pro]` marker and everything under it up to the next heading of the
  same or a higher level — is dropped, and a link into a gated section of
  any page, or to a page that is gated as a whole (`licensed`), is unlinked
  to its text. It is `nil` when the two renderings are identical, so
  `html/2` is the accessor. A page with `licensed` set is not shown at all
  in the Free edition, so its `free_html` is never built.
  """

  @enforce_keys [:slug, :title, :section, :order, :summary, :html, :toc, :sections]
  defstruct @enforce_keys ++ [verified: nil, licensed: nil, generated: false, free_html: nil]

  @typedoc "Which rendering of the guide a reader gets; see `ReactiveProxyWeb.UserDocs.edition/0`."
  @type edition :: :pro | :free

  @typedoc """
  One searchable unit: the page itself (`anchor` and `heading` nil, `text`
  is what precedes the first heading) or one `h2`/`h3` section. `text` is
  plain text — prose, list items, table cells and code — for
  `ReactiveProxyWeb.UserDocs.Search`. `pro?` is true inside a gated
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

  @type t :: %__MODULE__{
          slug: String.t(),
          title: String.t(),
          section: String.t(),
          order: integer(),
          summary: String.t(),
          verified: String.t() | nil,
          licensed: atom() | nil,
          generated: boolean(),
          html: String.t(),
          free_html: String.t() | nil,
          toc: [toc_entry()],
          sections: [search_entry()]
        }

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

  @doc "Whether `edition` shows the page at all: a `licensed` page is not part of the Free edition."
  @spec visible?(t(), edition()) :: boolean()
  def visible?(%__MODULE__{}, :pro), do: true
  def visible?(%__MODULE__{licensed: licensed}, :free), do: is_nil(licensed)
end
