defmodule AlterneraProxy.ExportImport.RefusalsTest do
  @moduledoc """
  A preview's refusals land on the entry they name, and a refused entry
  with no change of its own is listed as refused, so that the import page
  can leave it out.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.ExportImport.Refusals

  test "a name that begins another does not take the other's reason" do
    changes = [%{name: "Shop", action: :update, diff: %{}}]
    errors = [{"Shop: v2", "this tenant has no reverse site named Storefront"}]

    assert [
             %{name: "Shop", action: :update, errors: []},
             %{name: "Shop: v2", action: :refused, errors: [reason]}
           ] = Refusals.attach(changes, errors, "api_definition")

    assert reason =~ "no reverse site"
  end

  test "a listed entry gets its reasons; a nameless refusal lists nothing" do
    changes = [%{name: "Shop", action: :create, diff: %{}}]
    errors = [{"Shop", "first"}, {"Shop", "second"}, {nil, "no name"}]

    assert [%{name: "Shop", errors: ["first", "second"]}] =
             Refusals.attach(changes, errors, "api_definition")
  end
end
