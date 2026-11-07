defmodule AlterneraProxy.Pipelines.ExchangeOpenerTest do
  @moduledoc """
  The opener marker (`Plugin.Provisional.Analysis.exchange_opener/0`) as
  `Pipelines.StepAnalysis` reads it, and the order warning `FlowCheck`
  builds from its ranks.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.HoldTestPlugin
  alias AlterneraProxy.LogLevelHelpers
  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.StepAnalysis

  defmodule BadOpener do
    @moduledoc false
    use AlterneraProxy.Plugin,
      id: "bad_opener_test",
      name: "Bad opener",
      description: "Answers exchange_opener/0 with something else, for the tests.",
      feature: nil

    @impl true
    def init(settings), do: {:ok, settings || %{}}

    @impl true
    def request(_request, _opts, _context), do: :cont

    @impl true
    def editor, do: {:builtin, :exchange_guard}

    @impl true
    def describe(_settings), do: "Bad opener"

    def exchange_opener, do: %{close_does: "closes", holds: "Holds.", rank: -1}
  end

  test "the shipped openers, in the registry's order, ranked cache, breaker, throttle" do
    assert FlowCheck.opener_plugins() == ["throttle", "circuit_breaker", "response_cache"]
    assert FlowCheck.opener_names() == "Throttle, Circuit breaker or Response cache"

    ranks = Map.new(StepAnalysis.openers(), fn {id, _module, opener} -> {id, opener.rank} end)
    assert ranks["response_cache"] < ranks["circuit_breaker"]
    assert ranks["circuit_breaker"] < ranks["throttle"]
  end

  test "a plugin is read by id or by module; one that opens nothing reads nil" do
    assert %{refusal_status: "429"} = StepAnalysis.exchange_opener("throttle")
    assert %{refusal_status: "503"} = StepAnalysis.exchange_opener(:circuit_breaker)
    assert %{holds: "Holds a test term" <> _rest} = StepAnalysis.exchange_opener(HoldTestPlugin)
    refute Map.has_key?(StepAnalysis.exchange_opener(HoldTestPlugin), :rank)

    assert StepAnalysis.exchange_opener("rewrite") == nil
    assert StepAnalysis.exchange_opener("close") == nil
    assert StepAnalysis.exchange_opener("not_installed") == nil
    assert StepAnalysis.exchange_opener(nil) == nil
    refute StepAnalysis.opener?("rewrite")
  end

  test "an answer that is not an opener map is logged and read as nil" do
    LogLevelHelpers.raise_module_level(StepAnalysis, :warning)
    log = capture_log(fn -> assert StepAnalysis.exchange_opener(BadOpener) == nil end)
    assert log =~ "answered exchange_opener/0"
  end

  defp step(plugin, id, settings),
    do: %{"id" => id, "plugin" => plugin, "settings" => settings}

  defp closing(of), do: %{"id" => "#{of}-close", "plugin" => "close", "settings" => %{"of" => of}}

  test "openers in the order of their ranks are not warned about" do
    sections = %{
      "before" => [
        step("circuit_breaker", "b", %{}),
        step("throttle", "t", %{"max_concurrent" => 2})
      ],
      "after" => [closing("t"), closing("b")]
    }

    assert {:ok, _sections, warnings} = FlowCheck.check_with_warnings(sections, %{})
    refute Enum.any?(warnings, &(&1 =~ "stands after the"))
  end

  test "an opener after one of a higher rank is warned about, once per pair" do
    sections = %{
      "before" => [
        step("throttle", "t", %{"max_concurrent" => 2}),
        step("circuit_breaker", "b", %{})
      ],
      "after" => [closing("b"), closing("t")]
    }

    assert {:ok, _sections, warnings} = FlowCheck.check_with_warnings(sections, %{})

    assert [warning] = Enum.filter(warnings, &(&1 =~ "stands after the"))

    assert warning ==
             "before b: this Circuit breaker step stands after the Throttle step t, so a request " <>
               "it would answer or refuse at once still goes through t first; put the Circuit " <>
               "breaker step first"
  end
end
