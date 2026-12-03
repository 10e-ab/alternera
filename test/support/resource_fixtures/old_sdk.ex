defmodule Alternera.ResourceFixtures.OldSdk do
  @moduledoc "A resource package written against another contract major (registry tests)."
  use Alternera.Resource.Domain, id: "old_sdk", sdk: 2

  resources do
  end
end
