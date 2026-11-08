defmodule AlterneraProxy.Plugin.Editor.HeaderSuggestionsTest do
  @moduledoc """
  `Editor.HeaderSuggestions`: recorded names first, saying so, then the
  catalogue's without a name already recorded in another case; a value
  field's list from the catalogue, nil when there is none.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Editor.HeaderSuggestions
  alias AlterneraProxy.Plugin.HeaderCatalogue

  test "with nothing recorded, the catalogue's names with their descriptions" do
    names = HeaderSuggestions.names(:request)

    assert Enum.map(names, & &1.value) == HeaderCatalogue.names(:request)
    assert %{value: "Content-Type", description: "Media type of the body"} in names
  end

  test "recorded names come first, as recorded, and are not repeated" do
    names = HeaderSuggestions.names(:request, [{"content-type", "masked"}, {"X-Tenant", "t"}])

    assert [
             %{value: "content-type", description: "In the source exchange"},
             %{value: "X-Tenant", description: "In the source exchange"} | rest
           ] = names

    refute Enum.any?(rest, &(String.downcase(&1.value) == "content-type"))
    assert Enum.any?(rest, &(&1.value == "Accept"))
    assert length(names) == length(HeaderCatalogue.names(:request)) + 1
  end

  test "plain names are taken too, and blanks left out" do
    assert [%{value: "a"}] = HeaderSuggestions.recorded(["a", "", nil])
  end

  test "names_json/2 is names/2 as the hook reads it" do
    assert HeaderSuggestions.names_json(:response, ["Etag"]) |> Jason.decode!() |> hd() ==
             %{"value" => "Etag", "description" => "In the source exchange"}
  end

  test "values of a known header, nil without any" do
    assert [%{value: "application/json"} | _] =
             HeaderSuggestions.values(:request, "content-type")

    assert HeaderSuggestions.values(:request, "Cookie") == nil
    assert HeaderSuggestions.values(:request, "") == nil
    assert HeaderSuggestions.values(:response, nil) == nil
  end

  test "merge keeps the first spelling of a name" do
    assert HeaderSuggestions.merge([
             [%{value: "x-a", description: "first"}],
             [%{value: "X-A", description: "second"}, %{value: "X-B", description: nil}]
           ]) == [%{value: "x-a", description: "first"}, %{value: "X-B", description: nil}]
  end
end
