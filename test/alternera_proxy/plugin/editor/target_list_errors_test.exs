defmodule AlterneraProxy.Plugin.Editor.TargetListErrorsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.RowErrors
  alias AlterneraProxy.Plugin.Editor.TargetList

  describe "RowErrors.split/4" do
    test "splits by the label it is given, leaving other labels with the rest" do
      errors = [
        "Set value 2: it needs from (a place) or value",
        "Call: input 1: x",
        "Set value 9: y"
      ]

      assert {%{1 => "It needs from (a place) or value"}, ["Call: input 1: x", "Set value 9: y"]} =
               RowErrors.split(errors, "Set value", 2)

      assert {%{0 => "X"}, ["Set value 2: it needs from (a place) or value", "Set value 9: y"]} =
               RowErrors.split(errors, "input", 1)
    end
  end

  describe "TargetList.row_errors/3" do
    test "the first reason per row, capitalised, and the rest in order" do
      errors = [
        "Store: To row 2 (body): writes where row 1 writes",
        "Store: something else",
        "Store: To row 2: a second reason",
        "Store: To row 1: needs a location"
      ]

      assert {%{0 => "Needs a location", 1 => "Writes where row 1 writes"},
              ["Store: something else"]} = TargetList.row_errors(errors, 2)
    end

    test "a row past the last stays with the rest" do
      assert {%{}, ["Request: To row 3: x"]} = TargetList.row_errors(["Request: To row 3: x"], 2)
    end

    test "rewords a reason before capitalising it" do
      reword = &String.replace(&1, "row 1", "the returned value")

      assert {%{1 => "The returned value writes there"}, []} =
               TargetList.row_errors(["Script: To row 2: row 1 writes there"], 2, reword)
    end

    test "takes nil and messages that are not text" do
      assert {%{}, []} = TargetList.row_errors(nil, 1)
      assert {%{}, [:other]} = TargetList.row_errors([:other], 1)
    end
  end

  describe "LocationPicker.role_of_error/1" do
    test "a To row of any plugin is a target" do
      for message <- [
            "Request: To row 2 (headers · etag): x",
            "Validate: To row 1: x",
            "Script: To row 1 (body): x",
            "Store: To row 1: x",
            "Call: To row 1: x",
            "For each: To row 1 (errors): x",
            "My plugin: To row 4 (out): x"
          ] do
        assert LocationPicker.role_of_error(message) == "target", message
      end
    end

    test "a For each's array is each" do
      assert LocationPicker.role_of_error("For each: each: a variable needs a name") == "each"
      assert LocationPicker.role_of_error("For each: max_items is a whole number") == nil
    end

    test "an input row of a Call or a For each is an input" do
      assert LocationPicker.role_of_error("Call: input 2: page is passed twice") == "input"
      assert LocationPicker.role_of_error("For each: input 1: x") == "input"
      assert LocationPicker.role_of_error("Call: input page: x") == nil
    end

    test "keeps the other prefixes it reads" do
      assert LocationPicker.role_of_error("Request: targets: the response body goes to one place") ==
               "target"

      assert LocationPicker.role_of_error("Set value 2: x") == "target"
      assert LocationPicker.role_of_error("Transform source: x") == "source"
      assert LocationPicker.role_of_error("Script: a request step cannot read x") == "source"
      assert LocationPicker.role_of_error("Store: this step takes one To row") == nil
    end
  end
end
