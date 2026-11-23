defmodule AlterneraProxy.ResourceFixtures.Ordering do
  @moduledoc "A child resource listed before the parent it references (tenant cleanup tests)."
  use AlterneraProxy.Resource.Domain, id: "ordering"

  resources do
    resource AlterneraProxy.ResourceFixtures.Child
    resource AlterneraProxy.ResourceFixtures.Parent
  end
end
