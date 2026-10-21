defmodule ReactiveProxy.RegexCallSitesTest do
  @moduledoc """
  Holds `lib/` to one way of matching a pattern that is not the code's own.

  `Regex.match?/2`, `Regex.replace/3` and the other `Regex` functions run
  under the VM's default match limit and report a match that ran past it as
  "no match". For a pattern a tenant wrote that is 120 ms of CPU per attempt
  on input a client chooses, and for a masking pattern it is a body returned
  unmasked. `ReactiveProxy.RegexCache` has the limit and reports it, so a
  `Regex` call whose pattern is neither a `~r` literal nor a module attribute
  has to be there, or in a file listed below with the reason its patterns
  are the code's own.
  """
  use ExUnit.Case, async: true

  @own_patterns %{
    "lib/reactive_proxy/regex_cache.ex" => "the helper itself",
    "lib/reactive_proxy_web/ash_json_api_router.ex" => "a literal on the following line",
    "lib/reactive_proxy_web/user_docs/" => "the guide's own patterns; a search token is escaped",
    "lib/reactive_proxy_web/live/proxy_monitor/web_socket_messages_tab.ex" =>
      "a literal bound to a variable",
    "lib/reactive_proxy/testing/variable_substitutor.ex" => "a module attribute, piped in",
    "lib/reactive_proxy/testing/endpoint_template.ex" => "a list held in a module attribute",
    "lib/reactive_proxy/pipelines/wire_secrets.ex" => "module attributes, passed to a helper",
    "lib/reactive_proxy/pipelines/var_refs.ex" => "module attributes, passed to a helper",
    "lib/reactive_proxy/pipelines/store_refs.ex" => "module attributes, passed to a helper",
    "lib/reactive_proxy/pipelines/context_refs.ex" => "a module attribute, piped in",
    "lib/reactive_proxy/pipelines/store/cache_key.ex" => "module attributes, passed to a helper",
    "lib/reactive_proxy/observatory/" => "parses the output of the project's own test runs",
    "lib/reactive_proxy/conformance/" => "parses the output of the conformance suites",
    "lib/mix/" => "build tooling"
  }

  @call ~r/Regex\.(match\?|run|replace|scan|split|named_captures)\((?!\s*(@|~r))/

  test "no Regex call in lib/ takes a pattern that is not the code's own" do
    offenders =
      for path <- Path.wildcard("lib/**/*.ex"),
          not Enum.any?(Map.keys(@own_patterns), &String.starts_with?(path, &1)),
          {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Regex.match?(@call, line),
          not String.starts_with?(String.trim_leading(line), "#"),
          do: "#{path}:#{number}: #{String.trim(line)}"

    assert offenders == [],
           "match these through ReactiveProxy.RegexCache (match_compiled?/2, run_compiled/2, " <>
             "replace/3), or list the file in @own_patterns with the reason:\n" <>
             Enum.join(offenders, "\n")
  end

  test "every listed exception still exists" do
    for prefix <- Map.keys(@own_patterns) do
      assert Path.wildcard(prefix <> "*") != [] or File.exists?(prefix),
             "#{prefix} is listed in @own_patterns and no longer exists"
    end
  end
end
