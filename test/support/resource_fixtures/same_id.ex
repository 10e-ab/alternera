defmodule AlterneraProxy.ResourceFixtures.SameId do
  @moduledoc "A resource package whose id the finance package holds (registry tests)."
  use AlterneraProxy.Resource.Domain, id: "finance"

  resources do
  end
end
