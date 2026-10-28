defmodule AlterneraProxy.Suite.SharedSandboxInAsyncModulesTest do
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
          {line, call} <- shared_checkouts(source),
          do: "#{Path.relative_to(path, @root)}:#{line}: #{call}"

    assert offenders == [], """
    #{length(offenders)} call(s) put the sandbox in shared mode from an async module:

    #{Enum.join(offenders, "\n")}

    Pass `shared: false` (the test process and the processes that list it in
    `$callers` then reach its connections), or make the module
    `async: false` and say why.
    """
  end

  test "a call is read whole, however many lines it spans" do
    assert [{2, _}] = shared_checkouts("setup do\n  checkout_proxy_repos!()\nend")
    assert [{1, _}] = shared_checkouts("TestHelpers.checkout_proxy_repos!(\n  shared: true\n)")
    assert [{1, _}] = shared_checkouts("Sandbox.start_owner!(\n  Repo,\n  shared: true\n)")
    assert [{1, _}] = shared_checkouts("Sandbox.mode(\n  Repo,\n  {:shared, self()}\n)")

    assert shared_checkouts("checkout_proxy_repos!(\n  shared: false\n)") == []
    assert shared_checkouts("Sandbox.start_owner!(Repo, shared: false)") == []
    assert shared_checkouts("# checkout_proxy_repos!() in a comment") == []
    assert shared_checkouts(":ets.insert(table, {:shared, value})") == []
  end

  # `{line, call}` for every call in `source` that takes a shared owner. A
  # call is matched from its name to its closing parenthesis, so its
  # arguments may sit on lines of their own; comment lines are blanked first,
  # keeping the line numbers.
  defp shared_checkouts(source) do
    code =
      source
      |> String.split("\n")
      |> Enum.map_join("\n", fn line ->
        if String.starts_with?(String.trim_leading(line), "#"), do: "", else: line
      end)

    [
      # The helper's default is shared: anything but an explicit `false`.
      {~r/checkout_proxy_repos!\(([^)]*)\)/, &(not String.contains?(&1, "shared: false"))},
      {~r/start_owner!\(([^)]*)\)/, &Regex.match?(~r/shared:\s*true/, &1)},
      {~r/Sandbox\.mode\(([^)]*)/, &String.contains?(&1, "{:shared,")}
    ]
    |> Enum.flat_map(fn {call, shared?} ->
      call
      |> Regex.scan(code, return: :index)
      |> Enum.filter(fn [_whole, {start, length}] ->
        shared?.(binary_part(code, start, length))
      end)
      |> Enum.map(fn [{start, length}, _args] ->
        line = code |> binary_part(0, start) |> String.split("\n") |> length()
        {line, code |> binary_part(start, length) |> String.replace(~r/\s+/, " ")}
      end)
    end)
    |> Enum.sort()
  end
end
