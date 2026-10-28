defmodule AlterneraProxy do
  @moduledoc """
  AlterneraProxy keeps the contexts that define your domain
  and business logic.

  Contexts are also responsible for managing your data, regardless
  if it comes from the database, an external API or others.

  ## Boundary

  `AlterneraProxy.*` is one boundary (the `boundary` library's compiler,
  first in `mix.exs`'s `:compilers`) and depends on no other: a reference
  from here into `AlterneraProxyWeb.*` is a compiler warning, and CI compiles
  with `--warnings-as-errors`. `AlterneraProxy.Application` is a boundary of
  its own above both, because it starts the endpoint. Where the core needs a
  web piece it asks a module of its own that config names the web
  implementation of (`EndpointConfig`, `UserGuide`).
  """

  use Boundary, deps: [], exports: :all
end
