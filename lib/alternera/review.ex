defmodule Alternera.Review do
  @moduledoc """
  Review sessions over a tenant's changes. It holds no code of its own; the
  module is the root of the boundary below.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{Editing, Testing}],
    exports: :all
end
