defmodule Alternera.Plugin.Editor.ByMatchTest do
  @moduledoc """
  How a step editor shows a setting a Configuration step may fill
  (`Plugin.Editor.ByMatch`): the placeholder, the first choice, the note
  under a required field left empty and the hint under an empty list. The
  fields are real ones: Rate limit's `requests` (required, configurable),
  `burst` (optional), Pass client identity's `header` (`configurable: false`) and
  Request's `headers` (a list).
  """
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Alternera.Plugin.Editor.ByMatch
  alias Alternera.Plugins.PassClientIdentity
  alias Alternera.Plugins.RateLimit
  alias Alternera.Plugins.Request

  describe "placeholder/3" do
    test "says From Configuration, with the default or else the example after it" do
      assert ByMatch.placeholder(RateLimit, "burst", default: "Requests") ==
               "From Configuration (Requests)"

      assert ByMatch.placeholder(RateLimit, "requests", example: "10") ==
               "From Configuration, e.g. 10"

      assert ByMatch.placeholder(RateLimit, "requests") == "From Configuration"
    end

    test "names the values the Configuration steps set, then the default unless one is certain" do
      configured = %{
        "burst" => [
          %{value: 5, from: "Orders · api.example.com · step cfg", certain?: false},
          %{value: 20, from: "Admin · any host · step cfg", certain?: false},
          %{value: 5, from: "Partner · any host · step cfg", certain?: false}
        ],
        "requests" => [%{value: 10, from: "This pipeline · step cfg", certain?: true}]
      }

      assert ByMatch.placeholder(RateLimit, "burst", default: "Requests", configured: configured) ==
               "From Configuration (5 or 20, else Requests)"

      assert ByMatch.placeholder(RateLimit, "requests", example: "10", configured: configured) ==
               "From Configuration (10)"

      assert ByMatch.placeholder(RateLimit, "per_seconds", configured: configured) ==
               "From Configuration"

      assert ByMatch.placeholder(RateLimit, "burst",
               configured: %{"burst" => [%{value: 5, from: "x", certain?: false}]}
             ) == "From Configuration (5, else not set)"
    end

    test "a field no Configuration step may set keeps the editor's own" do
      assert ByMatch.placeholder(PassClientIdentity, "header", default: "Alternera-Client") ==
               "Alternera-Client"

      assert ByMatch.placeholder(PassClientIdentity, "header", example: "x", fallback: "y") == "y"
    end
  end

  describe "choice_label/4" do
    test "names the default after From Configuration" do
      assert ByMatch.choice_label(Request, "method", "GET") == "From Configuration (GET)"
      assert ByMatch.choice_label(Request, "method", nil) == "From Configuration"
    end

    test "is the fallback for a field no Configuration step may set" do
      assert ByMatch.choice_label(PassClientIdentity, "header", "x") == nil
      assert ByMatch.choice_label(PassClientIdentity, "header", "x", "None") == "None"
    end
  end

  describe "title/3" do
    test "lists where each value comes from, then the default" do
      configured = %{
        "follow_redirects" => [
          %{value: true, from: "Orders · api.example.com · step cfg", certain?: false}
        ]
      }

      assert ByMatch.title(Request, "follow_redirects", default: "off", configured: configured) ==
               "Set by Configuration steps, for the requests they match:\n" <>
                 "on: Orders · api.example.com · step cfg\nOtherwise the default: off."

      assert ByMatch.title(Request, "follow_redirects", default: "off") ==
               "No Configuration step sets it, so the default applies: off."

      assert ByMatch.title(PassClientIdentity, "header", default: "x") == nil
    end

    test "a context leaves out the hover of a field the step sets itself" do
      configured = %{"follow_redirects" => [%{value: true, from: "x", certain?: false}]}
      own = ByMatch.context(Request, configured, %{"follow_redirects" => false})
      empty = ByMatch.context(Request, configured, %{})

      assert ByMatch.title(own, "follow_redirects", default: "off") == nil
      assert ByMatch.title(empty, "follow_redirects", default: "off") =~ "on: x"

      assert ByMatch.choice_label(own, "follow_redirects", "off") ==
               "From Configuration (on, else off)"

      assert %{placeholder: "From Configuration (2xx)", title: "No Configuration step" <> _} =
               ByMatch.field(empty, "success_statuses", default: "2xx")
    end

    test "words a value by the editor's labels, else on/off and commas" do
      assert ByMatch.value_text("send", %{"send" => "always"}) == "always"
      assert ByMatch.value_text(false) == "off"
      assert ByMatch.value_text(["2xx", 304]) == "2xx, 304"
      assert ByMatch.value_text(String.duplicate("a", 50)) =~ ~r/^a{39}…$/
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
