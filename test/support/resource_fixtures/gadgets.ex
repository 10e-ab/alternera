defmodule Alternera.ResourceFixtures.Gadgets do
  @moduledoc "A resource package with every kind of form field and a custom screen (Resources UI tests)."
  use Alternera.Resource.Domain, id: "gadgets"

  resources do
    resource Alternera.ResourceFixtures.Gadget
  end
end
