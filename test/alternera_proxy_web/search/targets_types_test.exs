defmodule AlterneraProxyWeb.Search.TargetsTypesTest do
  @moduledoc """
  The Search page's targets take their identity from `AlterneraProxy.Search.Types`,
  which the saved-search tools read without the web layer. The page's tab
  order and the registry's must stay the same list.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Search.Types
  alias AlterneraProxyWeb.Search.Targets

  test "the targets are the types, in the same order" do
    assert Enum.map(Targets.all(), & &1.id()) == Enum.map(Types.all(), & &1.id)
    assert Targets.default().id() == Types.default().id
  end
end
