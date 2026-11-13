defmodule AlterneraProxy.Plugin.Editor.ByMatchTest do
  @moduledoc """
  How a step editor shows a setting a Configuration step may fill
  (`Plugin.Editor.ByMatch`): the placeholder, the first choice, the note
  under a required field left empty and the hint under an empty list. The
  fields are real ones: Rate limit's `requests` (required, configurable),
  `burst` (optional), Assert caller's `header` (`configurable: false`) and
  Request's `headers` (a list).
  """
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugin.Editor.ByMatch
  alias AlterneraProxy.Plugins.AssertCaller
  alias AlterneraProxy.Plugins.RateLimit
  alias AlterneraProxy.Plugins.Request

  describe "placeholder/3" do
    test "says From Configuration, with the default or else the example after it" do
      assert ByMatch.placeholder(RateLimit, "burst", default: "Requests") ==
               "From Configuration, else Requests"

      assert ByMatch.placeholder(RateLimit, "requests", example: "10") ==
               "From Configuration, e.g. 10"

      assert ByMatch.placeholder(RateLimit, "requests") == "From Configuration"
    end

    test "a field no Configuration step may set keeps the editor's own" do
      assert ByMatch.placeholder(AssertCaller, "header", default: "Alternera-Caller") ==
               "Alternera-Caller"

      assert ByMatch.placeholder(AssertCaller, "header", example: "x", fallback: "y") == "y"
    end
  end

  describe "choice_label/4" do
    test "names the default after From Configuration" do
      assert ByMatch.choice_label(Request, "method", "GET") == "From Configuration (GET)"
      assert ByMatch.choice_label(Request, "method", nil) == "From Configuration"
    end

    test "is the fallback for a field no Configuration step may set" do
      assert ByMatch.choice_label(AssertCaller, "header", "x") == nil
      assert ByMatch.choice_label(AssertCaller, "header", "x", "None") == "None"
    end
  end

  test "required_by_match?/3 holds for a required, configurable field left empty" do
    assert ByMatch.required_by_match?(RateLimit, "requests", nil)
    assert ByMatch.required_by_match?(RateLimit, "requests", "")
    refute ByMatch.required_by_match?(RateLimit, "requests", 10)
    refute ByMatch.required_by_match?(RateLimit, "burst", nil)
  end

  test "note/1 shows under an empty required field only" do
    assigns = %{}

    assert rendered_to_string(~H"""
           <ByMatch.note id="n" plugin={RateLimit} key="requests" value={nil} />
           """) =~ "a Configuration step must set it"

    assert rendered_to_string(~H"""
           <ByMatch.note id="n" plugin={RateLimit} key="requests" value={10} />
           """)
           |> String.trim() == ""
  end

  test "empty_hint/1 shows under an empty configurable list only" do
    assigns = %{}

    assert rendered_to_string(~H"""
           <ByMatch.empty_hint id="h" plugin={Request} key="headers" value={[]} />
           """) =~ "a Configuration step for these requests may set them"

    assert rendered_to_string(~H"""
           <ByMatch.empty_hint id="h" plugin={Request} key="headers" value={[%{"name" => "A"}]} />
           """)
           |> String.trim() == ""
  end
end
