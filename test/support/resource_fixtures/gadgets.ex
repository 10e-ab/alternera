defmodule AlterneraProxy.ResourceFixtures.Gadgets do
  @moduledoc "A resource package with every kind of form field and a custom screen (Resources UI tests)."
  use AlterneraProxy.Resource.Domain, id: "gadgets"

  resources do
    resource AlterneraProxy.ResourceFixtures.Gadget
  end
end
