defmodule AlterneraProxy.Plugin.LocationOuterTest do
  @moduledoc """
  The `outer` location, an Outer pipeline parameter (spec 059 FR-021, Q3,
  Q10; named `wrapper` until spec 063 D6): an inner parameter of the
  wrappers around a pipeline, which an inner pipeline writes with a To
  row. It is write only: the values are held beside the variables
  (`Location.outer_key/0`, read back with `Location.outer_values/1`)
  and the wrapper reads them as `input.<name>`. A variable of the same
  name is another value, and `""` is a value (FR-010).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Template

  defp location(name) do
    {:ok, location} = Location.parse(%{"in" => "outer", "name" => name})
    location
  end

  defp written(view), do: Location.outer_values(view)

  describe "parse/1" do
    test "a name, the input name rule, no path" do
      assert {:ok, %{in: :outer, name: "health"}} =
               Location.parse(%{"in" => "outer", "name" => "health"})

      assert {:error, _} = Location.parse(%{"in" => "outer", "name" => "1st"})
      assert {:error, _} = Location.parse(%{"in" => "outer"})
      assert {:error, _} = Location.parse(%{"in" => "outer", "name" => "a", "id" => "x"})
      assert {:error, _} = Location.parse(%{"in" => "outer", "name" => "a", "path" => "b"})
      assert "outer" in Location.kinds()
      refute "provided" in Location.kinds()
    end

    test "spec 059's name, wrapper, is refused, naming the new one (spec 063 K2)" do
      assert {:error, message} = Location.parse(%{"in" => "wrapper", "name" => "health"})
      assert message =~ "wrapper is now outer"
      refute "wrapper" in Location.kinds()
    end

    test "round-trips to its stored form" do
      assert Location.to_settings(location("health")) == %{"in" => "outer", "name" => "health"}
    end
  end

  describe "write" do
    test "a written value is held under the wrapper key, not read back" do
      {:ok, view} = Location.write(location("health"), [%{"ok" => true}], Location.empty_view())

      assert written(view) == %{"health" => [%{"ok" => true}]}
      assert view.vars[Location.outer_key()] == %{"health" => [%{"ok" => true}]}
      assert Location.outer_key() == "@outer"
      assert {:error, message} = Location.read(location("health"), view)
      assert message =~ "write only"
    end

    test "nothing written: no values" do
      assert written(Location.empty_view()) == nil
    end

    test "is not a variable: vars.health is another value" do
      {:ok, view} = Location.write(location("health"), "filled", Location.empty_view())
      {:ok, var} = Location.parse(%{"in" => "vars", "name" => "health"})

      assert Location.read(var, view) == :missing
      {:ok, view} = Location.write(var, "variable", view)
      assert written(view) == %{"health" => "filled"}
    end

    # JSON null is not writable: `nil` means "leave it as it is" across
    # `Location.write/3` (a Script returning nil writes nothing).
    test "an empty text is a value (FR-010)" do
      {:ok, view} = Location.write(location("a"), "", Location.empty_view())
      assert written(view) == %{"a" => ""}
    end

    test "any side may write it, none may read it" do
      for direction <- [:request, :response, :answer] do
        assert Location.allowed(location("health"), direction, :write) == :ok
        assert {:error, message} = Location.allowed(location("health"), direction, :read)
        assert message =~ "reads it as input health"
      end
    end

    test "held to the variable cap" do
      big = String.duplicate("x", Location.max_var_bytes() + 1)
      assert {:error, _} = Location.write(location("blob"), big, Location.empty_view())
    end
  end

  describe "the wrapper's read, input.<name>" do
    test "reads it in a template and as a location" do
      view = Map.put(Location.empty_view(), :input, %{"health" => %{"db" => "up"}})
      {:ok, input} = Location.parse(%{"in" => "input", "name" => "health", "path" => "db"})

      assert Location.read(input, view) == {:ok, "up"}
      assert Template.resolve("db is ${input.health.db}", view) == "db is up"
    end

    test "${provided.<name>} is no template any more" do
      {:ok, view} = Location.write(location("health"), "up", Location.empty_view())
      refute Template.resolve("[${provided.health}]", view) == "[up]"
    end
  end

  describe "mark_key/1" do
    # A variable's mark is its bare name, so no variable name may look like
    # the prefixed keys of a context name or an outer parameter.
    test "a context name and an outer parameter have keys no variable name can be" do
      assert Location.mark_key(location("health")) == "outer.health"

      {:ok, context} = Location.parse(%{"in" => "context", "name" => "health"})
      assert Location.mark_key(context) == "context.health"

      {:ok, var} = Location.parse(%{"in" => "vars", "name" => "health"})
      assert Location.mark_key(var) == "health"

      for name <- ["context.health", "outer.health"] do
        assert {:error, _reason} = Location.parse(%{"in" => "vars", "name" => name})
      end
    end
  end
end
