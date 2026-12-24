defmodule Alternera.Proxy.HeaderNameCaseTest do
  @moduledoc """
  A header name is lower-cased once, where its head is parsed
  (`Proxy.Streaming.Http1Head.parse_header_lines/1`; HTTP/2 names arrive
  lower case), and compared after that without another lower-casing: a
  parsed list is matched on its names as they are, and a name spelled as a
  client or a step wrote it is compared with `HeaderUtils.lower?/2`,
  `lower_in?/2` or `lower_among/2`, which test the size first.

  `String.downcase(name) == "host"` in a loop over a head lower-cases every
  name of the head to find one. A request head was lower-cased about 300
  times that way before this test; it reads the proxy's sources and fails
  on a comparison of a lower-casing.

  That shape is one of several, and the others are Credo's to find:
  `Alternera.Credo.Check.ProxyLowerCasing` (`credo/checks/`) flags every
  `String.downcase` and `HeaderUtils.downcase` in the sources that handle
  a head, where a lower-casing is `HeaderUtils.entering_name/1` (a name,
  where it enters) or `HeaderUtils.lower_value/1` (a value).
  """

  use ExUnit.Case, async: true

  @sources [
    "lib/alternera/proxy/**/*.ex",
    "lib/alternera/body_storage.ex",
    "lib/alternera/data_redactor.ex",
    "lib/alternera/assistant_traffic.ex",
    "lib/alternera/http_utils.ex",
    "lib/alternera/pipelines/runner.ex"
  ]

  @comparison ~r/(downcase(_ascii)?|entering_name|lower_value)\(.*\)\s*(==|!=|in)\s|(==|!=)\s*(HeaderUtils|String)\.(downcase|entering_name|lower_value)\(/

  # The comparisons that are not a header name looked for: each line as
  # written, with why it stands.
  @allowed [
    # Two hosts, neither known to be lower case.
    {"proxy/streaming/h2_holder_codec.ex",
     "HeaderUtils.lower_value(host) == HeaderUtils.lower_value(client_host)"},
    {"proxy/streaming/h2_holder_codec.ex",
     "HeaderUtils.lower_value(host) != HeaderUtils.lower_value(client_host)"},
    # A lookup by the lower-cased name in a map keyed that way.
    {"proxy/streaming/exchange_heads.ex",
     "Map.get(before, HeaderUtils.entering_name(to_string(name))) != text"},
    # Its boundary may not use `HeaderUtils`; trailers only.
    {"proxy/streaming/h1_grammar.ex",
     "String.downcase(trim_ows(raw_name)) in @forbidden_trailer_fields"},
    # A token's `typ` claim and a search filter, not a head on the request path.
    {"proxy/access_token.ex", "String.downcase(typ) in [@typ"},
    {"proxy/http_exchange.ex", ~s|String.downcase(to_string(key)) == "user-agent"|}
  ]

  test "no proxy module compares a lower-casing of a header name" do
    found =
      for pattern <- @sources,
          path <- Path.wildcard(pattern),
          {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          not String.starts_with?(String.trim_leading(line), "#"),
          Regex.match?(@comparison, line),
          not allowed?(path, line) do
        "#{path}:#{number}: #{String.trim(line)}"
      end

    assert found == [],
           "compare with HeaderUtils.lower?/2, lower_in?/2 or lower_among/2, or match a " <>
             "parsed list's names as they are:\n" <> Enum.join(found, "\n")
  end

  test "every allowed line is still there" do
    for {file, text} <- @allowed do
      assert File.read!(Path.join("lib/alternera", file)) =~ text,
             "#{file} no longer holds #{inspect(text)}: take it off the list"
    end
  end

  defp allowed?(path, line) do
    Enum.any?(@allowed, fn {file, text} ->
      String.ends_with?(path, file) and String.contains?(line, text)
    end)
  end
end
