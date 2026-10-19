defmodule ReactiveProxy.Plugins.LocationProvidedTest do
  @moduledoc """
  The `provided` location (spec 059 FR-021, Q3): a namespace of its own,
  beside the variables, that an inner pipeline writes with a To row and a
  wrapper reads. Parsed, written and read through `Plugins.Location`, and
  read as `${provided.<name>}` in a template; a variable of the same name
  is another value, and `""` is a value (FR-010).
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Plugins.Template

  defp location(name, path \\ nil) do
    settings = %{"in" => "provided", "name" => name}
    settings = if path, do: Map.put(settings, "path", path), else: settings
    {:ok, location} = Location.parse(settings)
    location
  end

  describe "parse/1" do
    test "a name and an optional path, the input name rule" do
      assert {:ok, %{in: :provided, name: "health"}} =
               Location.parse(%{"in" => "provided", "name" => "health"})

      assert {:error, _} = Location.parse(%{"in" => "provided", "name" => "1st"})
      assert {:error, _} = Location.parse(%{"in" => "provided"})
      assert {:error, _} = Location.parse(%{"in" => "provided", "name" => "a", "id" => "x"})
      assert "provided" in Location.kinds()
    end

    test "round-trips to its stored form" do
      assert Location.to_settings(location("health")) == %{"in" => "provided", "name" => "health"}
    end
  end

  describe "write and read" do
    test "a written value reads back; one never written is missing" do
      {:ok, view} = Location.write(location("health"), [%{"ok" => true}], Location.empty_view())

      assert Location.read(location("health"), view) == {:ok, [%{"ok" => true}]}
      assert Location.read(location("other"), view) == :missing
    end

    test "a path reads inside the value" do
      {:ok, view} = Location.write(location("health"), %{"db" => "up"}, Location.empty_view())
      assert Location.read(location("health", "db"), view) == {:ok, "up"}
    end

    test "is not a variable: vars.health is another value" do
      {:ok, view} = Location.write(location("health"), "provided", Location.empty_view())
      {:ok, var} = Location.parse(%{"in" => "vars", "name" => "health"})

      assert Location.read(var, view) == :missing
      {:ok, view} = Location.write(var, "variable", view)
      assert Location.read(location("health"), view) == {:ok, "provided"}
    end

    # JSON null is not writable: `nil` means "leave it as it is" across
    # `Location.write/3` (a Script returning nil writes nothing).
    test "an empty text is a value (FR-010)" do
      {:ok, view} = Location.write(location("a"), "", Location.empty_view())
      assert Location.read(location("a"), view) == {:ok, ""}
    end

    test "any side may write it" do
      for direction <- [:request, :response, :answer] do
        assert Location.allowed(location("health"), direction, :write) == :ok
      end
    end

    test "held to the variable cap" do
      big = String.duplicate("x", Location.max_var_bytes() + 1)
      assert {:error, _} = Location.write(location("blob"), big, Location.empty_view())
    end
  end

  describe "${provided.<name>}" do
    test "reads it in a template" do
      {:ok, view} = Location.write(location("health"), %{"db" => "up"}, Location.empty_view())

      assert Template.resolve("db is ${provided.health.db}", view) == "db is up"
    end

    test "reads nothing when no value was provided" do
      assert Template.resolve("[${provided.health}]", Location.empty_view()) == "[]"
    end
  end
end
