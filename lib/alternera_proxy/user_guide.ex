defmodule AlterneraProxy.UserGuide do
  @moduledoc """
  The in-app user guide as the core reads it (`Mcp.UserGuideTools`): the
  contract its implementation fulfils, and calls that go to it.

  The implementation is `AlterneraProxyWeb.UserDocs`. It is compiled from
  `docs/user/*.md` and from reference pages generated from the code, one of
  them from the web router, so it belongs to the web layer.
  `config/config.exs` names it under `:user_guide`, and the core calls it
  through this module without referencing the web layer.

  Pages, chunks and search entries are the implementation's maps
  (`AlterneraProxyWeb.UserDocs.Page`); the core reads their fields.
  """

  @typedoc "Which rendering of the guide a reader gets."
  @type edition :: :pro | :free

  @typedoc "A page of the guide: `slug`, `title`, `section`, `summary`, `licensed`, …"
  @type page :: map()

  @typedoc "A heading and what follows it: `anchor`, `heading`, `level`, `gated?`, `markdown`."
  @type chunk :: map()

  @callback edition() :: edition()
  @callback sections(edition()) :: [{String.t(), [page()]}]
  @callback fetch(String.t()) :: {:ok, page()} | :error
  @callback chunks(page(), edition()) :: [chunk()]
  @callback visible?(page(), edition()) :: boolean()
  @callback search_index(edition()) :: [map()]
  @callback gated_slugs() :: [String.t()]
  @callback search(String.t(), keyword()) :: [map()]
  @callback slugify(String.t()) :: String.t()
  @callback tenant_placeholder() :: String.t()

  @doc "The rendering this installation shows."
  @spec edition() :: edition()
  def edition, do: impl().edition()

  @doc "The pages `edition` shows, grouped by the guide's groups, in reading order."
  @spec sections(edition()) :: [{String.t(), [page()]}]
  def sections(edition), do: impl().sections(edition)

  @doc "Looks a page up by slug, whichever edition would show it."
  @spec fetch(String.t()) :: {:ok, page()} | :error
  def fetch(slug), do: impl().fetch(slug)

  @doc "The page's chunks as `edition` shows them."
  @spec chunks(page(), edition()) :: [chunk()]
  def chunks(page, edition), do: impl().chunks(page, edition)

  @doc "Whether `edition` shows the page."
  @spec visible?(page(), edition()) :: boolean()
  def visible?(page, edition), do: impl().visible?(page, edition)

  @doc "One entry per page and per heading that `edition` shows."
  @spec search_index(edition()) :: [map()]
  def search_index(edition), do: impl().search_index(edition)

  @doc "The slugs of the pages gated as a whole."
  @spec gated_slugs() :: [String.t()]
  def gated_slugs, do: impl().gated_slugs()

  @doc "Searches an index (`:index`, `:limit` in `opts`)."
  @spec search(String.t(), keyword()) :: [map()]
  def search(query, opts), do: impl().search(query, opts)

  @doc "The anchor a heading's text gets."
  @spec slugify(String.t()) :: String.t()
  def slugify(text), do: impl().slugify(text)

  @doc "The placeholder an `app:/tenants/…` link carries for the reader's tenant."
  @spec tenant_placeholder() :: String.t()
  def tenant_placeholder, do: impl().tenant_placeholder()

  defp impl, do: Application.fetch_env!(:alternera_proxy, :user_guide)
end
