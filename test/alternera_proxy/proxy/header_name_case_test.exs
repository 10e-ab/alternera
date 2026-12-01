defmodule AlterneraProxy.Proxy.HeaderNameCaseTest do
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
  """

  use ExUnit.Case, async: true

  @sources [
    "lib/alternera_proxy/proxy/**/*.ex",
    "lib/alternera_proxy/body_storage.ex",
    "lib/alternera_proxy/data_redactor.ex",
    "lib/alternera_proxy/assistant_traffic.ex",
    "lib/alternera_proxy/http_utils.ex",
    "lib/alternera_proxy/pipelines/runner.ex"
  ]

  @comparison ~r/downcase(_ascii)?\(.*\)\s*(==|!=|in)\s|(==|!=)\s*(HeaderUtils|String)\.downcase\(/

  # The comparisons that are not a header name looked for: each line as
  # written, with why it stands.
  @allowed [
    # Whether a name IS lower case (HTTP/2 refuses one that is not).
    {"proxy/streaming/bridge/header_translator.ex", "String.downcase(k) == k"},
    {"proxy/streaming/bridge/header_translator.ex", "String.downcase(name) == name"},
    {"proxy/streaming/body_rewrite.ex", "name == HeaderUtils.downcase(name)"},
    # Two hosts, neither known to be lower case.
    {"proxy/streaming/h2_holder_codec.ex",
     "String.downcase(host) == String.downcase(client_host)"},
    {"proxy/streaming/h2_holder_codec.ex",
     "String.downcase(host) != String.downcase(client_host)"},
    # A lookup by the lower-cased name in a map keyed that way.
    {"proxy/streaming/exchange_heads.ex",
     "Map.get(before, HeaderUtils.downcase(to_string(name))) != text"},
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
      assert File.read!(Path.join("lib/alternera_proxy", file)) =~ text,
             "#{file} no longer holds #{inspect(text)}: take it off the list"
    end
  end

  defp allowed?(path, line) do
    Enum.any?(@allowed, fn {file, text} ->
      String.ends_with?(path, file) and String.contains?(line, text)
    end)
  end
end
