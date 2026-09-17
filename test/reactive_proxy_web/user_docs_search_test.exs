defmodule ReactiveProxyWeb.UserDocsSearchTest do
  @moduledoc "Contract: `specs/039-user-guide-full/contracts/search.md`."
  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.UserDocs.Search

  # A small index in page order; entries in a page are in heading order.
  @index [
    %{
      slug: "getting-started",
      anchor: nil,
      title: "Getting started",
      heading: nil,
      pro?: false,
      text: "Point a client at the proxy. The first exchange arrives in the monitor."
    },
    %{
      slug: "getting-started",
      anchor: "https-traffic",
      title: "Getting started",
      heading: "HTTPS traffic",
      pro?: false,
      text: "The client opens a CONNECT tunnel. Trust the tenant CA once."
    },
    %{
      slug: "writing-rules",
      anchor: nil,
      title: "Writing rules",
      heading: nil,
      pro?: false,
      text: "A rule pairs conditions with an action. Mock responses are one action."
    },
    %{
      slug: "writing-rules",
      anchor: "mock-responses",
      title: "Writing rules",
      heading: "Mock responses",
      pro?: false,
      text: "A mock answers without contacting the upstream. status_code 503 json body"
    },
    %{
      slug: "mocks",
      anchor: nil,
      title: "Mocks",
      heading: nil,
      pro?: false,
      text: "Serve a stored response instead of forwarding."
    },
    %{
      slug: "scenarios",
      anchor: "scheduled-scenarios",
      title: "Scenarios",
      heading: "Scheduled scenarios",
      pro?: true,
      text: "Run a scenario on a cron schedule. | Field | Value | | cron | */5 * * * * |"
    }
  ]

  defp search(query, opts \\ []), do: Search.search(query, Keyword.put(opts, :index, @index))

  test "a title match outranks a heading match, which outranks a body match" do
    [first, second | rest] = search("mock")
    assert {first.slug, first.anchor} == {"mocks", nil}
    assert {second.slug, second.anchor} == {"writing-rules", "mock-responses"}
    assert Enum.map(rest, &{&1.slug, &1.anchor}) == [{"writing-rules", nil}]
    assert first.score > second.score and second.score > hd(rest).score
  end

  test "ties keep page order then heading order" do
    results = search("client")
    assert Enum.map(results, & &1.anchor) == [nil, "https-traffic"]
  end

  test "drops tokens shorter than two characters and ignores case and punctuation" do
    assert search("a") == []
    assert search("MOCK, a!") |> Enum.map(& &1.slug) |> hd() == "mocks"
  end

  test "an empty or whitespace query returns nothing" do
    assert search("") == []
    assert search("   ") == []
  end

  test "code and table text is searchable" do
    assert [%{slug: "writing-rules", anchor: "mock-responses"}] = search("status_code")
    assert [%{slug: "scenarios", pro?: true}] = search("cron")
  end

  test "the snippet surrounds the first body hit, or opens the section for title and heading hits" do
    [hit] = search("tunnel")
    assert hit.snippet =~ "CONNECT tunnel"
    assert String.length(hit.snippet) <= 130

    [title_hit | _] = search("mocks")
    assert title_hit.snippet =~ "Serve a stored response"
  end

  test "body occurrences count at most five per token" do
    text = String.duplicate("word ", 40)
    index = [%{slug: "a", anchor: nil, title: "A", heading: nil, pro?: false, text: text}]
    [hit] = Search.search("word", index: index)
    assert hit.score == 5
  end

  test "a hit after a character that grows when downcased still builds a snippet" do
    # `\u0130` is two UTF-8 bytes and downcases to three (`i` + a combining
    # dot), so an offset found in a downcased copy no longer lines up with the
    # original. Slicing the original at it cut mid-codepoint and raised out of
    # the search event.
    text = "\u0130stanbul " <> String.duplicate("filler ", 30) <> "needle at the end"
    index = [%{slug: "a", anchor: nil, title: "A", heading: nil, pro?: false, text: text}]

    assert [hit] = Search.search("needle", index: index)
    assert hit.snippet =~ "needle"
    assert String.valid?(hit.snippet)
  end

  test "a snippet match is case-insensitive" do
    text = "The " <> String.duplicate("filler ", 30) <> "NEEDLE sits here"
    index = [%{slug: "a", anchor: nil, title: "A", heading: nil, pro?: false, text: text}]

    assert [hit] = Search.search("needle", index: index)
    assert hit.snippet =~ "NEEDLE"
  end

  test "limit caps the result list" do
    assert length(search("the", limit: 1)) == 1
    assert length(search("the")) > 1
  end

  test "results carry slug, anchor, title, heading, snippet, score and pro?" do
    [hit] = search("scheduled")

    assert %{
             slug: "scenarios",
             anchor: "scheduled-scenarios",
             title: "Scenarios",
             heading: "Scheduled scenarios",
             pro?: true,
             score: score,
             snippet: snippet
           } = hit

    assert is_integer(score) and is_binary(snippet)
  end
end
