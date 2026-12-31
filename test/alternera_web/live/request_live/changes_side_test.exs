defmodule AlterneraWeb.RequestLive.ChangesSideTest do
  @moduledoc """
  A change side by side (`RequestLive.Changes.side_rows/4`): a long text
  by its lines, a changed line next to the one it replaced, unchanged
  lines folded; a list item by item, unchanged items kept.
  """

  use ExUnit.Case, async: true

  alias AlterneraWeb.RequestLive.Changes

  test "a text pairs a changed line with the one it replaced and folds the rest" do
    change = %{
      "from" => "Intro\n\n- **Already built:** create\n- Lines: retry\nOutro",
      "to" => "Intro\n\n- **Built:** create, validate\nOutro\n- New line"
    }

    assert Changes.side_rows("purpose", change, [], %{}) == [
             {:fold, ["Intro"]},
             {:changed, "- **Already built:** create", "- **Built:** create, validate"},
             {:changed, "- Lines: retry", nil},
             {:fold, ["Outro"]},
             {:changed, nil, "- New line"}
           ]
  end

  test "a text that was empty is all new" do
    assert Changes.side_rows("purpose", %{"from" => nil, "to" => "One\nTwo"}, [], %{}) ==
             [{:changed, nil, "One"}, {:changed, nil, "Two"}]
  end

  test "a list keeps its unchanged items and pairs a changed one" do
    names = %{"px" => "PX", "ifs" => "IFS"}

    change = %{
      "from" => [
        %{"name" => "Update", "from" => ["px"], "to" => ["ifs"]},
        %{"name" => "Validate", "from" => ["px"], "to" => ["ifs"]}
      ],
      "to" => [
        %{"name" => "Update", "from" => ["px"], "to" => ["ifs"]},
        %{"name" => "Validate", "from" => ["px"], "to" => ["ifs"], "pipeline_id" => "p1"}
      ]
    }

    assert [{:same, same}, {:changed, old, new}] = Changes.side_rows("_flows", change, [], names)
    assert same =~ "Update"
    assert old =~ "Validate" and new =~ "Validate"
    assert new =~ "pipeline named"
  end
end
