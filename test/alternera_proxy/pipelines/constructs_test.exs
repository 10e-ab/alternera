defmodule AlterneraProxy.Pipelines.ConstructsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Constructs

  test "each construct is listed under the id its __construct__/0 answers" do
    for module <- Constructs.all() do
      id = module.__construct__().id
      assert Constructs.fetch(id) == {:ok, module}
      assert Constructs.kind(id) == Constructs.kind_of(module)
      assert Constructs.kind(id) == String.to_existing_atom(id)
    end

    assert Constructs.ids() == Enum.map(Constructs.all(), & &1.__construct__().id)
  end
end
