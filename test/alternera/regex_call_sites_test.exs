defmodule Alternera.RegexCallSitesTest do
  @moduledoc """
  Holds `lib/` to one way of matching a pattern that is not the code's own.

  `Regex.match?/2`, `Regex.replace/3` and the other `Regex` functions run
  under the VM's default match limit and report a match that ran past it as
  "no match". For a pattern a tenant wrote that is 120 ms of CPU per attempt
  on input a client chooses, and for a masking pattern it is a body returned
  unmasked. `Alternera.RegexCache` has the limit and reports it, so a
  `Regex` call whose pattern is neither a `~r` literal nor a module attribute
  has to be there, or in a file listed below with the reason its patterns
  are the code's own.
  """
  use ExUnit.Case, async: true

  @own_patterns %{
    "lib/alternera/regex_cache.ex" => "the helper itself",
    "lib/alternera/alerts/release_check.ex" => "a literal, piped in",
    "lib/alternera/conversations/inbound.ex" => "literals on the following line",
    "lib/alternera_web/controllers/document_controller.ex" => "a literal bound to a variable",
    "lib/alternera_web/ash_json_api_router.ex" => "a literal on the following line",
    "lib/alternera_web/user_docs/" => "the guide's own patterns; a search token is escaped",
    "lib/alternera_web/live/proxy_monitor/web_socket_messages_tab.ex" =>
      "a literal bound to a variable",
    "lib/alternera/variable_placeholders.ex" => "a module attribute, piped in",
    "lib/alternera/testing/endpoint_template.ex" => "a list held in a module attribute",
    "lib/alternera/pipelines/wire_secrets.ex" => "module attributes, passed to a helper",
    "lib/alternera/pipelines/var_refs.ex" => "module attributes, passed to a helper",
    "lib/alternera/pipelines/store_refs.ex" => "module attributes, passed to a helper",
    "lib/alternera/pipelines/context_refs.ex" => "a module attribute, piped in",
    "lib/alternera/pipelines/explore.ex" => "module attributes, in a list",
    "lib/alternera/pipelines/step_refs.ex" =>
      "~r literals around an escaped step id, passed to a helper",
    "lib/alternera/pipelines/refs/rewrite.ex" =>
      "~r literals around an escaped name, built by a helper",
    "lib/alternera/pipelines/refs.ex" =>
      "a fixed template prefix around an escaped name (retarget)",
    "lib/alternera/pipelines/store/cache_key.ex" => "module attributes, passed to a helper",
    "lib/alternera/mask_token.ex" => "a module attribute, and a pattern around an escaped value",
    "lib/alternera/observatory/" => "parses the output of the project's own test runs",
    "lib/alternera/conformance/" => "parses the output of the conformance suites",
    "lib/alternera_web/live/components/assistant_sidebar.ex" => "a module attribute, piped in",
    "lib/alternera_web/live/request_live/builder.ex" => "a list held in a module attribute",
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
           "match these through Alternera.RegexCache (match_compiled?/2, run_compiled/2, " <>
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
