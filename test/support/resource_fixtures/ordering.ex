defmodule Alternera.ResourceFixtures.Ordering do
  @moduledoc "A child resource listed before the parent it references (tenant cleanup tests)."
  use Alternera.Resource.Domain, id: "ordering"

  resources do
    resource Alternera.ResourceFixtures.Child
    resource Alternera.ResourceFixtures.Parent
  end
end
