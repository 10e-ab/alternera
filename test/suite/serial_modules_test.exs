defmodule Alternera.Suite.SerialModulesTest do
  @moduledoc """
  Every test module that runs serially says why.

  `mix test` runs the `async: false` modules one at a time, after every async
  module has finished, so they set the suite's wall time: in September 2026
  they were 91s of a 134s run, up from 13s in August, mostly from new files
  that were serial by default rather than by need. A module that has to be
  serial (a global app-env key, a named singleton, shared-mode sandbox,
  partition DDL that locks a shared parent) is fine; one that is serial for
  no stated reason is the cheapest place to win the time back.

  The reason goes in the moduledoc or a comment, on a line that contains
  `async: false` — the phrase most of the suite already uses:

      # async: false — attaches a global :telemetry handler.

  `serial_modules_without_reason.txt` lists the modules that predate this
  check. It may only shrink: a listed module that turns async, gains a
  reason, or disappears fails here until its line is removed.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @allowlist Path.join(__DIR__, "serial_modules_without_reason.txt")

  test "every serial test module states why it is serial" do
    grandfathered = grandfathered()

    missing =
      serial_modules()
      |> Enum.reject(& &1.reason?)
      |> Enum.map(& &1.module)
      |> Enum.reject(&MapSet.member?(grandfathered, &1))

    assert missing == [], """
    #{length(missing)} test module(s) run serially without saying why:

    #{Enum.map_join(missing, "\n", &"  #{&1}")}

    Make the module `async: true`, or state the reason in its moduledoc or a
    comment on a line containing `async: false`, e.g.

        # async: false — attaches a global :telemetry handler.

    Serial modules run one at a time after every async one, so each costs
    the whole suite its full run time.
    """
  end

  test "the grandfather list only names serial modules that still lack a reason" do
    unexplained =
      serial_modules()
      |> Enum.reject(& &1.reason?)
      |> MapSet.new(& &1.module)

    stale =
      grandfathered()
      |> Enum.reject(&MapSet.member?(unexplained, &1))
      |> Enum.sort()

    assert stale == [], """
    Remove these from #{Path.relative_to(@allowlist, @root)}; they are async
    now, state a reason, or no longer exist:

    #{Enum.map_join(stale, "\n", &"  #{&1}")}
    """
  end

  defp grandfathered do
    @allowlist
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> MapSet.new()
  end

  # One entry per `use <Something>Case` that is not `async: true`, keyed by
  # "path:Module" so a file holding two modules lists each on its own.
  defp serial_modules do
    @root
    |> Path.join("test/**/*_test.exs")
    |> Path.wildcard()
    |> Enum.flat_map(&serial_modules_in/1)
  end

  defp serial_modules_in(path) do
    relative = Path.relative_to(path, @root)

    path
    |> File.read!()
    |> String.split(~r/^(?=defmodule )/m)
    |> Enum.flat_map(fn chunk ->
      with [_, module] <- Regex.run(~r/^defmodule ([\w.]+)/, chunk),
           # The `use` with the lines it continues onto (each ending in a
           # comma), where the formatter puts a long option list.
           [use_line | _] <- Regex.run(~r/^\s*use [\w.]+Case\b(?:.*,\n)*.*$/m, chunk),
           false <- use_line =~ "async: true" do
        [%{module: "#{relative}:#{module}", reason?: reason?(chunk)}]
      else
        _ -> []
      end
    end)
  end

  defp reason?(chunk) do
    chunk
    |> String.split("\n")
    |> Enum.any?(fn line ->
      line =~ "async: false" and not (line =~ ~r/^\s*use [\w.]+Case\b/)
    end)
  end
end
