defmodule Alternera.ResourceFixtures.SameId do
  @moduledoc "A resource package whose id the finance package holds (registry tests)."
  use Alternera.Resource.Domain, id: "finance"

  resources do
  end
end
