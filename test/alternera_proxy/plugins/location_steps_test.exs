defmodule AlterneraProxy.Plugins.LocationStepsTest do
  @moduledoc """
  The location `{"in": "steps"}` (spec 056 S2, `contracts/step-outputs.md`):
  an earlier step's output, read only. `id` names the step, `output` one of
  its outputs (`body`, `status`, `headers`, `outputs`, …), `key` a header
  or a named output, `path` a JSON path into the value. The view's `steps`
  is the current scope's outputs, by step id.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Location

  defp parse!(settings) do
    {:ok, location} = Location.parse(settings)
    location
  end

  defp view do
    Map.put(Location.empty_view(), :steps, %{
      "item" => %{
        "body" => ~s({"PartNo":"P-1","Items":[{"Sku":"a"}]}),
        "status" => 200,
        "headers" => %{"content-type" => "application/json", "etag" => "\"v1\""}
      },
      "inbound-check" => %{"body" => "ok", "outputs" => %{"ids" => [1, 2], "n" => 2}}
    })
  end

  describe "parse/1" do
    test "the contract's three forms" do
      assert Location.parse(%{
               "in" => "steps",
               "id" => "item",
               "output" => "body",
               "path" => "PartNo"
             }) ==
               {:ok, %{in: :steps, id: "item", output: "body", key: nil, path: ["PartNo"]}}

      assert Location.parse(%{
               "in" => "steps",
               "id" => "google-languages",
               "output" => "headers",
               "key" => "content-type"
             }) ==
               {:ok,
                %{
                  in: :steps,
                  id: "google-languages",
                  output: "headers",
                  key: "content-type",
                  path: nil
                }}

      assert Location.parse(%{
               "in" => "steps",
               "id" => "inbound-check",
               "output" => "outputs",
               "key" => "ids"
             }) ==
               {:ok, %{in: :steps, id: "inbound-check", output: "outputs", key: "ids", path: nil}}
    end

    test "a whole output, and an empty path, have no path" do
      assert {:ok, %{in: :steps, id: "a", output: "status", key: nil, path: nil}} =
               Location.parse(%{"in" => "steps", "id" => "a", "output" => "status"})

      assert {:ok, %{path: nil}} =
               Location.parse(%{"in" => "steps", "id" => "a", "output" => "body", "path" => "$"})
    end

    test "refuses what it cannot use" do
      assert {:error, _} = Location.parse(%{"in" => "steps", "output" => "body"})
      assert {:error, _} = Location.parse(%{"in" => "steps", "id" => " ", "output" => "body"})
      assert {:error, _} = Location.parse(%{"in" => "steps", "id" => "a"})
      assert {:error, _} = Location.parse(%{"in" => "steps", "id" => "a", "output" => 1})

      assert {:error, _} =
               Location.parse(%{"in" => "steps", "id" => "a", "output" => "body", "name" => "x"})

      assert {:error, _} =
               Location.parse(%{"in" => "steps", "id" => "a", "output" => "body", "path" => 1})
    end

    test "steps is one of the kinds" do
      assert "steps" in Location.kinds()
    end

    test "to_settings/1 gives back what parse/1 takes" do
      for settings <- [
            %{"in" => "steps", "id" => "a", "output" => "body"},
            %{"in" => "steps", "id" => "a", "output" => "body", "path" => "value.0.No"},
            %{"in" => "steps", "id" => "a", "output" => "headers", "key" => "etag"},
            %{"in" => "steps", "id" => "a", "output" => "outputs", "key" => "ids"}
          ] do
        assert settings |> parse!() |> Location.to_settings() == settings
      end
    end
  end

  test "side/1: exchange-level, like a variable" do
    assert Location.side(parse!(%{"in" => "steps", "id" => "a", "output" => "body"})) ==
             :exchange

    assert Location.body(parse!(%{"in" => "steps", "id" => "a", "output" => "body"})) == nil
  end

  test "describe/1 names the step and the output" do
    text = Location.describe(parse!(%{"in" => "steps", "id" => "langs", "output" => "body"}))
    assert text =~ "langs"
    assert text =~ "body"

    text =
      Location.describe(
        parse!(%{"in" => "steps", "id" => "langs", "output" => "headers", "key" => "etag"})
      )

    assert text =~ "etag"
  end

  describe "read/2" do
    test "a whole output, a JSON path into a body, a header, a named output" do
      assert {:ok, ~s({"PartNo":"P-1","Items":[{"Sku":"a"}]})} =
               Location.read(
                 parse!(%{"in" => "steps", "id" => "item", "output" => "body"}),
                 view()
               )

      assert {:ok, "P-1"} =
               Location.read(
                 parse!(%{
                   "in" => "steps",
                   "id" => "item",
                   "output" => "body",
                   "path" => "PartNo"
                 }),
                 view()
               )

      assert {:ok, "a"} =
               Location.read(
                 parse!(%{
                   "in" => "steps",
                   "id" => "item",
                   "output" => "body",
                   "path" => "Items.0.Sku"
                 }),
                 view()
               )

      assert {:ok, 200} =
               Location.read(
                 parse!(%{"in" => "steps", "id" => "item", "output" => "status"}),
                 view()
               )

      assert {:ok, "\"v1\""} =
               Location.read(
                 parse!(%{
                   "in" => "steps",
                   "id" => "item",
                   "output" => "headers",
                   "key" => "ETag"
                 }),
                 view()
               )

      assert {:ok, [1, 2]} =
               Location.read(
                 parse!(%{
                   "in" => "steps",
                   "id" => "inbound-check",
                   "output" => "outputs",
                   "key" => "ids"
                 }),
                 view()
               )
    end

    test "a step that did not run, an output it has not, a key or path that leads nowhere: missing" do
      for settings <- [
            %{"in" => "steps", "id" => "ghost", "output" => "body"},
            %{"in" => "steps", "id" => "inbound-check", "output" => "status"},
            %{"in" => "steps", "id" => "item", "output" => "headers", "key" => "x-none"},
            %{"in" => "steps", "id" => "item", "output" => "body", "path" => "Nope"}
          ] do
        assert Location.read(parse!(settings), view()) == :missing
      end
    end

    test "a view without steps reads missing" do
      assert Location.read(
               parse!(%{"in" => "steps", "id" => "a", "output" => "body"}),
               Location.empty_view()
             ) == :missing
    end
  end

  describe "read only" do
    test "allowed/3 lets every direction read and none write" do
      location = parse!(%{"in" => "steps", "id" => "a", "output" => "body"})

      for direction <- [:request, :response, :answer] do
        assert :ok = Location.allowed(location, direction, :read)
        assert {:error, message} = Location.allowed(location, direction, :write)
        assert message =~ "read only"
      end
    end

    test "write/3 refuses" do
      location = parse!(%{"in" => "steps", "id" => "item", "output" => "body"})
      assert {:error, _} = Location.write(location, "x", view())
    end
  end
end
