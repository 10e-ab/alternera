defmodule AlterneraProxy.Search do
  @moduledoc """
  The Search domain for managing saved searches, table layouts and query functionality.
  """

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
