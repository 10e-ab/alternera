defmodule AlterneraProxy.RegexCallSitesTest do
  @moduledoc """
  Holds `lib/` to one way of matching a pattern that is not the code's own.

  `Regex.match?/2`, `Regex.replace/3` and the other `Regex` functions run
  under the VM's default match limit and report a match that ran past it as
  "no match". For a pattern a tenant wrote that is 120 ms of CPU per attempt
  on input a client chooses, and for a masking pattern it is a body returned
  unmasked. `AlterneraProxy.RegexCache` has the limit and reports it, so a
  `Regex` call whose pattern is neither a `~r` literal nor a module attribute
  has to be there, or in a file listed below with the reason its patterns
  are the code's own.
  """
  use ExUnit.Case, async: true

  @own_patterns %{
    "lib/alternera_proxy/regex_cache.ex" => "the helper itself",
    "lib/alternera_proxy/plugins/transform/regex.ex" =>
      "Transform's own helper, under RegexCache's match limit",
    "lib/alternera_proxy_web/ash_json_api_router.ex" => "a literal on the following line",
    "lib/alternera_proxy_web/user_docs/" => "the guide's own patterns; a search token is escaped",
    "lib/alternera_proxy_web/live/proxy_monitor/web_socket_messages_tab.ex" =>
      "a literal bound to a variable",
    "lib/alternera_proxy/variable_placeholders.ex" => "a module attribute, piped in",
    "lib/alternera_proxy/testing/endpoint_template.ex" => "a list held in a module attribute",
    "lib/alternera_proxy/pipelines/wire_secrets.ex" => "module attributes, passed to a helper",
    "lib/alternera_proxy/pipelines/var_refs.ex" => "module attributes, passed to a helper",
    "lib/alternera_proxy/pipelines/store_refs.ex" => "module attributes, passed to a helper",
    "lib/alternera_proxy/pipelines/context_refs.ex" => "a module attribute, piped in",
    "lib/alternera_proxy/pipelines/explore.ex" => "module attributes, in a list",
    "lib/alternera_proxy/pipelines/step_refs.ex" =>
      "~r literals around an escaped step id, passed to a helper",
    "lib/alternera_proxy/pipelines/refs/rewrite.ex" =>
      "~r literals around an escaped name, built by a helper",
    "lib/alternera_proxy/pipelines/refs.ex" =>
      "a fixed template prefix around an escaped name (retarget)",
    "lib/alternera_proxy/plugins/script/rename.ex" =>
      "~r literals around an escaped name, built by a helper",
    "lib/alternera_proxy/pipelines/store/cache_key.ex" => "module attributes, passed to a helper",
    "lib/alternera_proxy/plugins/script/reads.ex" => "module attributes, passed to a helper",
    "lib/alternera_proxy/mask_token.ex" =>
      "a module attribute, and a pattern around an escaped value",
    "lib/alternera_proxy/observatory/" => "parses the output of the project's own test runs",
    "lib/alternera_proxy/conformance/" => "parses the output of the conformance suites",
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
           "match these through AlterneraProxy.RegexCache (match_compiled?/2, run_compiled/2, " <>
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
