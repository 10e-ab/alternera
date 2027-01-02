defmodule Alternera.Plugins.Lua54ConformanceTest do
  @moduledoc """
  How close the Lua 5.4 step is to Script: every case of
  `Alternera.ScriptConformance` run through the Lua 5.4 plugin
  (`alternera_plugin_lua54`, from alternera-wasm), held to what Script's native Lua 5.4
  engine is held to (`ScriptConformance.expect(c, :native)`): real Lua
  5.4's answer where the case records one, but Script's `pairs` order and
  error positions. Where that target copies Luerl's refusals at save (the
  `\\z` escape, `goto`), the step compiles the language as it is and is held
  to 5.4's answer.

  Of the 288 cases, 262 pass, 4 differ on purpose and 22 use what the step
  does not offer; the two lists below name them. A case in neither list
  must pass; a case that differs must fail as it says, and one not offered
  must fail for want of what it uses (its error names the missing
  function), so the lists stay true as the step grows: when a Later row
  lands, its cases move out of `@not_offered`.

  The step's own promises are tested in its package
  (`test/lua54_api_test.exs`).
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.Lua54
  alias Alternera.ScriptConformance

  # What the step does not offer, by group and case: the Later rows of the
  # guide page.
  @not_offered %{
    "xml" => :xml,
    "time and random" => %{
      "seeded random repeats" => :random_seed,
      "seeded sequence is pinned" => :random_seed
    },
    "os" => :os,
    "sandbox" => %{"os.execute is gone" => :os},
    "records" => %{"xml records" => :xml}
  }

  # Where the step answers differently on purpose: a script over its memory
  # limit fails as `memory_limit`, which names the limit and how to raise
  # it, where Script fails as a script error; and Stream mode answers for a
  # held body as for a streamed one, of which only the first byte is read to
  # tell that it is no array, where Script parses a held body to tell JSON
  # from text.
  @differs %{
    "limits" => %{
      "a doubling string hits the memory limit" => :memory_limit,
      "deep recursion fails" => :memory_limit,
      "a growing table hits the memory limit" => :memory_limit
    },
    "records" => %{"each on text skips" => :each_not_an_array}
  }

  @context %{
    phase: :response_body,
    side: :response,
    tenant_vars: %{},
    content_type: "application/json"
  }

  for {group, cases} <- ScriptConformance.groups() do
    describe group do
      for {c, index} <- Enum.with_index(cases) do
        @group group
        @index index
        test c.id do
          c = ScriptConformance.case(@group, @index)
          {result, _log} = with_log(fn -> run(c) end)
          expect = expect(c)

          case listed(@group, c.id) do
            nil ->
              assert ScriptConformance.meets?(result, expect), failure(result, expect, c)

            {:differs, :memory_limit} ->
              assert {:error, "memory_limit", _message, _extra} = result

            {:differs, :each_not_an_array} ->
              assert result == {:skip, :each_not_an_array}

            {:not_offered, reason} ->
              assert missing?(result, reason),
                     "#{c.id} no longer fails for want of #{reason}: it gave " <>
                       "#{inspect(result, limit: 20, printable_limit: 200)}; " <>
                       "take it out of @not_offered if it passes now"
          end
        end
      end
    end
  end

  test "the counts in the moduledoc are the lists'" do
    all = for {group, cases} <- ScriptConformance.groups(), c <- cases, do: listed(group, c.id)

    assert {length(all), Enum.count(all, &match?({:differs, _}, &1)),
            Enum.count(all, &match?({:not_offered, _}, &1))} == {288, 4, 22}
  end

  # Whether `result` is the failure of a script that reaches for what the
  # step does not offer: the missing function named in the error, or, for XML
  # records, a body the step does not take for an array.
  defp missing?({:error, "script_error", message, _extra}, reason),
    do: message =~ missing_pattern(reason)

  defp missing?({:skip, :each_not_an_array}, :xml), do: true
  defp missing?(_result, _reason), do: false

  defp missing_pattern(:xml), do: ~r/global 'xml'/
  defp missing_pattern(:os), do: ~r/global 'os'|to 'pairs' \(table expected, got nil\)/
  defp missing_pattern(:random_seed), do: ~r/field 'seed'/

  # The cases where Script's native engine copies a Luerl refusal at save
  # and the step compiles 5.4 as it is.
  @language_as_is ["z escape", "goto"]

  defp expect(%{id: id, lua54: lua54}) when id in @language_as_is, do: lua54
  defp expect(c), do: ScriptConformance.expect(c, :native)

  defp listed(group, id) do
    cond do
      reason = reason(@differs, group, id) -> {:differs, reason}
      reason = reason(@not_offered, group, id) -> {:not_offered, reason}
      true -> nil
    end
  end

  defp reason(list, group, id) do
    case Map.get(list, group) do
      nil -> nil
      %{} = by_case -> Map.get(by_case, id)
      reason -> reason
    end
  end

  # Runs `c` as ScriptConformance.run/2 runs it on Script, normalised the
  # same way: the new body is the one the step wrote.
  defp run(c) do
    settings =
      %{"direction" => Map.get(c, :direction, "response")}
      |> Map.merge(Map.get(c, :settings, %{}))
      |> Map.put("source", c.source)

    case Lua54.init(settings) do
      {:error, reasons} ->
        {:refused, reasons}

      {:ok, _} ->
        step = PluginTest.step!(Lua54, settings)

        context =
          @context
          |> Map.put(:tenant_id, "lua54-conformance-#{System.unique_integer([:positive])}")
          |> Map.merge(Map.get(c, :context, %{}))
          |> time_left(Map.get(c, :limits, []))
          |> PluginTest.context()

        step
        |> PluginTest.run_step(:response_body, Map.get(c, :body, "{}"), context)
        |> normalise()
    end
  end

  defp time_left(context, limits) do
    case Keyword.get(limits, :timeout_ms) do
      nil -> context
      ms -> Map.put(context, :time_left_ms, ms)
    end
  end

  defp normalise({:ok, body, summary}), do: {:ok, body, summary}

  defp normalise({:ok, body, summary, extras}) do
    written =
      Enum.find_value(Map.get(extras, :writes, []), body, fn
        {%{in: :response_body}, value} -> value
        _write -> nil
      end)

    {:ok, written, Map.merge(summary, extras)}
  end

  defp normalise({:error, type, message}), do: {:error, to_string(type), message, %{}}
  defp normalise({:error, type, message, extra}), do: {:error, to_string(type), message, extra}
  defp normalise(other), do: other

  defp failure(result, expect, c) do
    """
    Lua 5.4 gave #{inspect(result, limit: 50, printable_limit: 400)}
    expected #{inspect(expect)}
    source:
    #{c.source}
    """
  end
end
