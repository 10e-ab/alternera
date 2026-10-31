defmodule AlterneraProxy.Search do
  @moduledoc """
  The Search domain for managing saved searches, table layouts and query functionality.
  """

  use AlterneraProxy.DomainBoundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.{Observatory, Proxy}],
    exports: :all

  use Ash.Domain,
    validate_config_inclusion?: false

  resources do
    resource AlterneraProxy.Search.SavedSearch
    resource AlterneraProxy.Search.TableLayout
    resource AlterneraProxy.Search.TableLayoutDefault
  end

  authorization do
    authorize :by_default
  end
end
