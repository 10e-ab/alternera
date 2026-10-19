defmodule ReactiveProxy.Plugins.LocationWrapperTest do
  @moduledoc """
  The `wrapper` location (spec 059 FR-021, Q3, Q10): a wrapper parameter
  of the wrappers around a pipeline, which an inner pipeline writes with a
  To row. It is write only: the values are held beside the variables
  (`Location.wrapper_key/0`, read back with `Location.wrapper_values/1`)
  and the wrapper reads them as `input.<name>`. A variable of the same
  name is another value, and `""` is a value (FR-010). The old
  `provided` location is refused with a message naming its replacement.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Plugins.Template

  defp location(name) do
    {:ok, location} = Location.parse(%{"in" => "wrapper", "name" => name})
    location
  end

  defp written(view), do: Location.wrapper_values(view)

  describe "parse/1" do
    test "a name, the input name rule, no path" do
      assert {:ok, %{in: :wrapper, name: "health"}} =
               Location.parse(%{"in" => "wrapper", "name" => "health"})

      assert {:error, _} = Location.parse(%{"in" => "wrapper", "name" => "1st"})
      assert {:error, _} = Location.parse(%{"in" => "wrapper"})
      assert {:error, _} = Location.parse(%{"in" => "wrapper", "name" => "a", "id" => "x"})
      assert {:error, _} = Location.parse(%{"in" => "wrapper", "name" => "a", "path" => "b"})
      assert "wrapper" in Location.kinds()
      refute "provided" in Location.kinds()
    end

    test "round-trips to its stored form" do
      assert Location.to_settings(location("health")) == %{"in" => "wrapper", "name" => "health"}
    end

    test "the old provided location is refused, naming the replacement" do
      assert {:error, message} = Location.parse(%{"in" => "provided", "name" => "health"})
      assert message =~ ~s|"wrapper"|
      assert message =~ "input"
    end
  end

  describe "write" do
    test "a written value is held under the wrapper key, not read back" do
      {:ok, view} = Location.write(location("health"), [%{"ok" => true}], Location.empty_view())

      assert written(view) == %{"health" => [%{"ok" => true}]}
      assert view.vars[Location.wrapper_key()] == %{"health" => [%{"ok" => true}]}
      assert Location.wrapper_key() == "@wrapper"
      assert {:error, message} = Location.read(location("health"), view)
      assert message =~ "write only"
    end

    test "a recording from before Q10 is read under the wrapper key" do
      assert Location.with_legacy_wrapper_key(%{"@provided" => %{"health" => 1}, "x" => 2}) ==
               %{"@wrapper" => %{"health" => 1}, "x" => 2}

      assert Location.with_legacy_wrapper_key(%{"x" => 2}) == %{"x" => 2}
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
end
