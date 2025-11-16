defmodule ReactiveProxy.Search do
  @moduledoc """
  The Search domain for managing saved searches and query functionality.
  """

  use Ash.Domain,
    validate_config_inclusion?: false

  resources do
    resource ReactiveProxy.Search.SavedSearch
  end

  authorization do
    authorize :by_default
  end
end
