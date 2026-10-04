defmodule ReactiveProxy.Suite.SharedSandboxInAsyncModulesTest do
  @moduledoc """
  No async test module puts the SQL sandbox in shared mode.

  Shared mode is global: from the moment a test takes a shared owner, every
  process in the VM that has no connection of its own uses that owner's, and
  the tests running beside it lose theirs. Their rows land in the wrong
  transaction ("tenant does not exist", an empty list where a row was just
  inserted) and, when the shared owner's test ends, their queries fail with
  "owner exited" or "connection is closed". The failures show up in whichever
  tests happened to run at that moment, never in the one that caused them:
  one async module calling `checkout_proxy_repos!()` with its default made
  six unrelated tests fail in CI.

  `TestHelpers.checkout_proxy_repos!/1` defaults to shared, for serial
  modules. An async module passes `shared: false`.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  test "an async module never takes a shared sandbox owner" do
    offenders =
      for path <- Path.wildcard(Path.join(@root, "test/**/*_test.exs")),
          # This file names the calls it looks for.
          path != __ENV__.file,
          source = File.read!(path),
          Regex.match?(~r/^\s*use\s+\S+,.*async:\s*true/m, source),
          {line, number} <- source |> String.split("\n") |> Enum.with_index(1),
          not String.starts_with?(String.trim_leading(line), "#"),
          shared_checkout?(line),
          do: "#{Path.relative_to(path, @root)}:#{number}: #{String.trim(line)}"

    assert offenders == [], """
    #{length(offenders)} line(s) put the sandbox in shared mode from an async module:

    #{Enum.join(offenders, "\n")}

    Pass `shared: false` (the test process and the processes that list it in
    `$callers` then reach its connections), or make the module
    `async: false` and say why.
    """
  end

  defp shared_checkout?(line) do
    (String.contains?(line, "checkout_proxy_repos!(") and
       not String.contains?(line, "shared: false")) or
      Regex.match?(~r/Sandbox\.mode\(.*\{:shared,/, line) or
      Regex.match?(~r/start_owner!\(.*shared:\s*true/, line)
  end
end
