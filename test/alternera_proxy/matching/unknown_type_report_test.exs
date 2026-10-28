defmodule AlterneraProxy.Matching.UnknownTypeReportTest do
  @moduledoc """
  An unknown condition type never matches, where pipelines used to ignore
  it, so a stored condition of such a type turns its pipeline off. It is
  reported once per type per node.
  """

  # async: false — changes the global Logger level and writes node-wide
  # :persistent_term report keys.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Matching

  setup do
    previous = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous) end)
    :ok
  end

  test "an unknown type is reported once and never matches" do
    type = "legacy_#{System.unique_integer([:positive])}"
    condition = %{"type" => type, "value" => "x"}

    first = capture_log(fn -> refute Matching.evaluate(condition, %{method: "GET"}) end)
    second = capture_log(fn -> refute Matching.evaluate(condition, %{method: "GET"}) end)

    assert first =~ type
    # capture_log takes every process's log, and a shared buffer may log
    # in the same moment: only the report itself must not come again.
    refute second =~ type
  end

  test "a known type missing its value is not reported as unknown" do
    log = capture_log(fn -> refute Matching.evaluate(%{"type" => "method"}, %{method: "GET"}) end)
    refute log =~ "is not known"
  end
end
