defmodule AlterneraProxy.Plugins.LocationContextTest do
  @moduledoc """
  The `context` place (spec 063 FR-021, FR-021b, FR-022, FR-025, FR-026):
  read by name with an optional path, written whole by name only, once,
  converted to the type the writing pipeline declares (`context_types` on
  the view), held to the variable byte cap, and never a variable.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Location

  defp location(settings) do
    {:ok, location} = Location.parse(Map.put(settings, "in", "context"))
    location
  end

  defp view(context \\ %{}, types \\ %{"request_id" => "text", "n" => "number", "doc" => "json"}) do
    Location.empty_view() |> Map.put(:context, context) |> Map.put(:context_types, types)
  end

  describe "parse/1" do
    test "a name, the input name rule, an optional path" do
      assert %{in: :context, name: "request_id"} = location(%{"name" => "request_id"})

      assert %{in: :context, name: "doc", path: ["a", "0"]} =
               location(%{"name" => "doc", "path" => "a.0"})

      assert {:error, message} = Location.parse(%{"in" => "context", "name" => "1st"})
      assert message =~ "a context name needs a name"
      assert "context" in Location.kinds()
    end

    test "round-trips to its stored form" do
      assert Location.to_settings(location(%{"name" => "doc", "path" => "a.b"})) ==
               %{"in" => "context", "name" => "doc", "path" => "a.b"}
    end
  end

  describe "read/2" do
    test "the value, or a value inside it, or missing (C15, C20, C21)" do
      view = view(%{"request_id" => "r1", "doc" => %{"a" => [10, 20]}})

      assert Location.read(location(%{"name" => "request_id"}), view) == {:ok, "r1"}
      assert Location.read(location(%{"name" => "doc", "path" => "a.1"}), view) == {:ok, 20}
      assert Location.read(location(%{"name" => "doc", "path" => "b"}), view) == :missing
      assert Location.read(location(%{"name" => "other"}), view) == :missing
      assert Location.read(location(%{"name" => "request_id"}), Location.empty_view()) == :missing
    end

    test "is not a variable: vars.request_id is another value (C23)" do
      {:ok, var} = Location.parse(%{"in" => "vars", "name" => "request_id"})
      view = view(%{"request_id" => "context"}) |> Map.put(:vars, %{"request_id" => "variable"})

      assert Location.read(var, view) == {:ok, "variable"}
      assert Location.read(location(%{"name" => "request_id"}), view) == {:ok, "context"}
    end
  end

  describe "write/3" do
    test "sets the value, converted to its declared type (C5)" do
      assert {:ok, view} = Location.write(location(%{"name" => "n"}), "42", view())
      assert view.context == %{"n" => 42}

      assert {:ok, view} = Location.write(location(%{"name" => "doc"}), ~s({"a":1}), view())
      assert view.context == %{"doc" => %{"a" => 1}}
    end

    test "a value that does not convert fails (C11)" do
      assert {:error, message} = Location.write(location(%{"name" => "n"}), "x", view())
      assert message =~ "context n must be a number"
    end

    test "is written once: a second write of a set name fails, the first value stays (C10)" do
      {:ok, view} = Location.write(location(%{"name" => "request_id"}), "r1", view())

      assert {:error, message} = Location.write(location(%{"name" => "request_id"}), "r2", view)
      assert message =~ "context request_id is already set"
      assert view.context == %{"request_id" => "r1"}
    end

    test "a name this pipeline does not declare is not written" do
      assert {:error, message} = Location.write(location(%{"name" => "other"}), "x", view())
      assert message =~ "context other is not declared by this pipeline"
    end

    test "a value over the variable byte cap fails (C12)" do
      big = String.duplicate("a", Location.max_var_bytes() + 1)
      assert {:error, message} = Location.write(location(%{"name" => "request_id"}), big, view())
      assert message =~ "context request_id would hold"
    end

    test "with a path it is refused before it runs (C14)" do
      assert {:error, message} =
               Location.allowed(location(%{"name" => "doc", "path" => "a"}), :request, :write)

      assert message =~ "written whole"
    end

    test "does not count as a variable (C23)" do
      {:ok, view} = Location.write(location(%{"name" => "request_id"}), "r1", view())
      assert view.vars == %{}
    end
  end
end
