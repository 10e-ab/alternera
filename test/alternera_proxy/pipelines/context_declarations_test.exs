defmodule AlterneraProxy.Pipelines.ContextDeclarationsTest do
  @moduledoc """
  A pipeline's context declaration (spec 063 FR-020, D15, D18): a list of
  `{name, type, description}`, at most 32, names unique and following the
  input name rule, no `required` and no `default`; normalized as stored,
  and a value converted to its declared type as a write takes it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ContextDeclarations

  describe "errors/1" do
    test "a valid declaration has none (C1)" do
      assert ContextDeclarations.errors([
               %{"name" => "request_id"},
               %{
                 "name" => "timestamp",
                 "type" => "text",
                 "description" => "yyyy-MM-ddTHH:mm:ssZ"
               },
               %{"name" => "tenant", "type" => "json"}
             ]) == []

      assert ContextDeclarations.errors(nil) == []
      assert ContextDeclarations.errors([]) == []
    end

    test "each entry it refuses is named (C2)" do
      assert [message] = ContextDeclarations.errors([%{"name" => "1st"}])
      assert message =~ "context 1 (1st)"
      assert message =~ "a letter or _ first"

      assert [message] = ContextDeclarations.errors([%{"name" => "a"}, %{"name" => "a"}])
      assert message =~ "context 2 (a): declared twice"

      assert [message] = ContextDeclarations.errors([%{"name" => "a", "type" => "date"}])
      assert message =~ "the type is text, number, boolean or json"

      assert [message] = ContextDeclarations.errors([%{"name" => "a", "required" => true}])
      assert message =~ "unknown key(s) required"

      assert [message] = ContextDeclarations.errors([%{"name" => "a", "default" => "x"}])
      assert message =~ "unknown key(s) default"

      assert [message] = ContextDeclarations.errors([%{"name" => "a", "description" => 1}])
      assert message =~ "the description is text"

      assert [message] = ContextDeclarations.errors(["a"])
      assert message =~ "an object with a name"

      assert ["context must be a list"] = ContextDeclarations.errors(%{})
    end

    test "at most 32 (C2)" do
      assert [message] = ContextDeclarations.errors(for i <- 1..33, do: %{"name" => "c#{i}"})
      assert message =~ "at most 32"
    end
  end

  describe "normalize/1" do
    test "string keys, trimmed names, the type and description made explicit (C1)" do
      assert ContextDeclarations.normalize([%{name: " request_id "}]) == [
               %{"name" => "request_id", "type" => "text", "description" => ""}
             ]

      assert ContextDeclarations.normalize(nil) == []
    end
  end

  describe "names/1 and type_of/2" do
    test "the declared names, and a name's type" do
      declaration = [%{"name" => "a"}, %{"name" => "n", "type" => "number"}]

      assert ContextDeclarations.names(declaration) == ["a", "n"]
      assert ContextDeclarations.type_of(declaration, "n") == "number"
      assert ContextDeclarations.type_of(declaration, "a") == "text"
      assert ContextDeclarations.type_of(declaration, "missing") == nil
    end
  end

  describe "convert/2" do
    test "as a parameter's value converts (Declarations.convert/2)" do
      assert ContextDeclarations.convert("42", "number") == {:ok, 42}
      assert ContextDeclarations.convert("x", "number") == :error
      assert ContextDeclarations.convert(%{"a" => 1}, "text") == {:ok, ~s({"a":1})}
      assert ContextDeclarations.convert(~s({"a":1}), "json") == {:ok, %{"a" => 1}}
      assert ContextDeclarations.convert("true", "boolean") == {:ok, true}
    end
  end
end
