defmodule Alternera.Search do
  @moduledoc """
  The Search domain for managing saved searches, table layouts and query functionality.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{Observatory, Pipelines, Proxy}],
    exports: :all

  use Ash.Domain,
    validate_config_inclusion?: false

  resources do
    resource Alternera.Search.SavedSearch
    resource Alternera.Search.TableLayout
    resource Alternera.Search.TableLayoutDefault
  end

  authorization do
    authorize :by_default
  end
end
