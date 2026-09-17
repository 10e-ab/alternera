defmodule ReactiveProxyWeb.UserDocs.Page do
  @moduledoc "One rendered page of the user guide; see `ReactiveProxyWeb.UserDocs`."

  @enforce_keys [:slug, :title, :section, :order, :summary, :html, :toc, :sections]
  defstruct @enforce_keys ++ [verified: nil, licensed: nil, generated: false]

  @typedoc """
  One searchable unit: the page itself (`anchor` and `heading` nil, `text`
  is what precedes the first heading) or one `h2`/`h3` section. `text` is
  plain text — prose, list items, table cells and code — for
  `ReactiveProxyWeb.UserDocs.Search`.
  """
  @type search_entry :: %{
          slug: String.t(),
          anchor: String.t() | nil,
          title: String.t(),
          heading: String.t() | nil,
          text: String.t(),
          pro?: boolean()
        }

  @typedoc "`{level, id, text, pro?}` — `pro?` when the heading carried the `[pro]` marker."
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
          toc: [toc_entry()],
          sections: [search_entry()]
        }
end
