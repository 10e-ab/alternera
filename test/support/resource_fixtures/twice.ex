defmodule Alternera.ResourceFixtures.Twice do
  @moduledoc "A resource package with two resources of one id (registry tests)."
  use Alternera.Resource.Domain, id: "twice"

  resources do
    resource Alternera.ResourceFixtures.TwiceA
    resource Alternera.ResourceFixtures.TwiceB
  end
end
