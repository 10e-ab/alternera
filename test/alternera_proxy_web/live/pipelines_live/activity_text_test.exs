defmodule AlterneraProxyWeb.PipelinesLive.ActivityTextTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.ActivityText

  defp entry(type, attrs \\ %{}),
    do: Map.merge(%{"type" => type, "by" => "Anna", "client_kind" => "user"}, attrs)

  test "operations read as who did what where" do
    assert ActivityText.describe(entry("insert_node", %{"target" => "before"})) ==
             "Anna added a step to before"

    assert ActivityText.describe(entry("remove_node", %{"target" => "script-2"})) ==
             "Anna removed script-2"

    assert ActivityText.describe(entry("move_node", %{"target" => "script-2"})) ==
             "Anna moved script-2"

    assert ActivityText.describe(
             entry("set_node", %{"target" => "script-2", "field" => "description"})
           ) == "Anna changed the description of script-2"

    assert ActivityText.describe(
             entry("set_meta", %{"by" => "Claude", "field" => "host_pattern"})
           ) ==
             "Claude set host_pattern"

    assert ActivityText.describe(entry("set_label", %{"target" => "team"})) ==
             "Anna set the label team"

    assert ActivityText.describe(entry("add_condition", %{"target" => "match"})) ==
             "Anna added a condition to match"

    assert ActivityText.describe(
             entry("set_cache", %{"target" => "rates-cache", "field" => "skip_lookup_when"})
           ) == "Anna changed the skip-lookup conditions of rates-cache"
  end

  test "settings changes never show a value" do
    text =
      ActivityText.describe(
        entry("set_settings", %{"target" => "call-1", "settings" => %{"token" => "secret"}})
      )

    assert text == "Anna changed the settings of call-1"
    refute text =~ "secret"
  end

  test "saves and outside changes" do
    assert ActivityText.describe(entry("save", %{"by" => "Johan"})) == "Saved by Johan"

    assert ActivityText.describe(entry("take theirs", %{"by" => "Bob"})) ==
             "Taken from the stored pipeline by Bob"

    assert ActivityText.describe(entry("discard")) == "Unsaved changes discarded by Anna"

    assert ActivityText.describe(entry("diverged", %{"by" => "dev-agent"})) ==
             "Saved outside this session by dev-agent"

    assert ActivityText.describe(entry("resynced", %{"by" => nil})) ==
             "Re-synced with another instance"

    assert ActivityText.describe(entry("followed the stored pipeline", %{"by" => nil})) ==
             "Followed the stored pipeline"
  end

  test "an unknown type or a missing name still reads" do
    assert ActivityText.describe(%{"type" => "something_new"}) == "Someone changed the pipeline"
  end

  describe "condense/1" do
    test "merges back-to-back repeats by the same person on the same thing" do
      typing =
        for n <- 1..10,
            do: entry("set_node", %{"target" => "tag", "field" => "description", "rev" => n})

      other =
        entry("set_node", %{
          "target" => "tag",
          "field" => "description",
          "by" => "Bob",
          "rev" => 11
        })

      again = entry("set_node", %{"target" => "tag", "field" => "description", "rev" => 12})

      assert [
               %{entry: %{"rev" => 10}, count: 10},
               %{entry: %{"by" => "Bob"}, count: 1},
               %{entry: %{"rev" => 12}, count: 1}
             ] = ActivityText.condense(typing ++ [other, again])
    end

    test "keeps different fields, targets and types apart, and never merges saves" do
      entries = [
        entry("set_node", %{"target" => "tag", "field" => "description"}),
        entry("set_node", %{"target" => "tag", "field" => "timeout_ms"}),
        entry("set_node", %{"target" => "other", "field" => "timeout_ms"}),
        entry("save"),
        entry("save")
      ]

      assert length(ActivityText.condense(entries)) == 5
      assert ActivityText.condense([]) == []
    end
  end
end
