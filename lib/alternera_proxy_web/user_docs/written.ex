defmodule AlterneraProxyWeb.UserDocs.Written do
  @moduledoc """
  The written pages of the user guide, every `docs/user/*.md` file, rendered
  by `AlterneraProxyWeb.UserDocs.Builder` while `mix compile` runs.

  `AlterneraProxyWeb.UserDocs` reads `pages/0` at compile time and adds the
  generated reference pages. The written pages are a module of their own
  because the generators read the proxy core at compile time, so
  `UserDocs` recompiles on a core edit; rendering the Markdown files is
  most of what compiling the guide costs, and it happens here, which only
  a page or the builder itself recompiles.
  """

  alias AlterneraProxyWeb.UserDocs.{Builder, Page}

  @docs_dir Path.expand("../../../docs/user", __DIR__)
  @paths Builder.discover_files(@docs_dir)

  for path <- @paths, do: @external_resource(path)

  @doc false
  # `@external_resource` recompiles this module when a listed file changes,
  # but a page added or removed afterwards is on no list, so /docs and
  # Help's compile-time topic check kept the old set until a forced compile.
  # Mix asks this before every compile.
  def __mix_recompile__?, do: Builder.discover_files(@docs_dir) != @paths

  @pages Enum.map(@paths, &Builder.build_page/1)

  @doc "Every written page, in file order, before the guide-wide pass in `UserDocs`."
  @spec pages() :: [Page.t()]
  def pages, do: @pages
end
