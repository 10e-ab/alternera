defmodule AlterneraProxy.ResourceFixtures.Twice do
  @moduledoc "A resource package with two resources of one id (registry tests)."
  use AlterneraProxy.Resource.Domain, id: "twice"

  resources do
    resource AlterneraProxy.ResourceFixtures.TwiceA
    resource AlterneraProxy.ResourceFixtures.TwiceB
  end
end
