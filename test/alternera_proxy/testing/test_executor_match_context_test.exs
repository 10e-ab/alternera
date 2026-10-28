defmodule AlterneraProxy.Testing.TestExecutorMatchContextTest do
  @moduledoc """
  Test executions must record WHICH ENGINE matched, the way pipeline executions
  do. `match_type` on the resource means something else (header vs
  conditions) and is constrained to those two values, so the engine mode
  rides in `matched_conditions` — a plain map attribute, no migration.

  Compiled test modules return `match_type: :compiled`; the interpreted
  matcher returns `:conditions` (or `:header` for an explicit test-id
  header). Both of the latter are the interpreted engine.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.TestExecutor

  describe "match_context/2" do
    test "a compiled match is recorded as compiled" do
      context = TestExecutor.match_context(%{match_type: :compiled, version: 28}, 42)

      assert context.evaluation_mode == :compiled
      assert context.compiled_tests_version == 28
      assert context.matching_duration_us == 42
    end

    test "conditions and header matches are the interpreted engine" do
      assert TestExecutor.match_context(%{match_type: :conditions}, 1).evaluation_mode ==
               :interpreted

      assert TestExecutor.match_context(%{match_type: :header}, 1).evaluation_mode ==
               :interpreted
    end

    test "an absent match_type does not claim compiled" do
      assert TestExecutor.match_context(%{}, 1).evaluation_mode == :interpreted
    end

    test "the lookup duration is carried through instead of the hardcoded 0" do
      assert TestExecutor.match_context(%{match_type: :compiled}, 137).matching_duration_us == 137
    end
  end

  describe "match_context_map/1" do
    test "extracts mode and version for the execution row" do
      source = %{evaluation_mode: :compiled, compiled_tests_version: 7, other: :ignored}

      assert TestExecutor.match_context_map(source) == %{
               evaluation_mode: :compiled,
               compiled_tests_version: 7
             }
    end

    test "is empty when the source predates the annotation" do
      # Distinguishes "not recorded" from a real value, so the UI can show
      # a placeholder rather than guessing interpreted.
      assert TestExecutor.match_context_map(%{test_id: "x"}) == %{}
      assert TestExecutor.match_context_map(nil) == %{}
    end

    test "ignores an unrecognised mode rather than storing it" do
      assert TestExecutor.match_context_map(%{evaluation_mode: :something_else}) == %{}
    end
  end

  describe "execution_match_fields/2 (the record_execution path)" do
    # Mocks WITHOUT request assertions never enter create_mock_test_execution;
    # they are recorded by record_execution/7, which builds these two fields
    # from match_info. That path showed "-" for Mode in the UI while spies
    # showed it correctly.

    test "a compiled match records the mode and normalizes match_type" do
      # The shape a COMPILED match produces: match_type: :compiled and NO
      # :matched_conditions key. Dot access on that key used to raise here.
      fields = TestExecutor.execution_match_fields(%{match_type: :compiled, version: 3}, 55)

      # :compiled would violate the attribute's one_of [:header, :conditions]
      assert fields.match_type == :conditions
      assert fields.matched_conditions.evaluation_mode == :compiled
      assert fields.matched_conditions.compiled_tests_version == 3
    end

    test "an interpreted match keeps its condition details and adds the mode" do
      fields =
        TestExecutor.execution_match_fields(
          %{match_type: :conditions, matched_conditions: %{"path" => "/mode"}},
          55
        )

      assert fields.match_type == :conditions
      assert fields.matched_conditions["path"] == "/mode"
      assert fields.matched_conditions.evaluation_mode == :interpreted
    end

    test "a header match keeps match_type :header" do
      fields = TestExecutor.execution_match_fields(%{match_type: :header}, 1)

      assert fields.match_type == :header
      assert fields.matched_conditions.evaluation_mode == :interpreted
    end

    test "the caller's context supplies the response delay" do
      # match_info alone does not know the TEST, so it cannot know the delay.
      # Recording without the caller's context left a delayed mock with the
      # sleep correctly excluded from its execution time but reported nowhere:
      # a 5-second mock rendered as a few microseconds and no explanation.
      context =
        TestExecutor.match_context(%{match_type: :compiled}, 55, %{response_delay_ms: 80})
        |> Map.put(:response_delay_us, 81_200)

      fields = TestExecutor.execution_match_fields(%{match_type: :compiled}, 55, context)

      assert fields.matched_conditions.response_delay_us == 81_200
      assert fields.matched_conditions.response_delay_ms == 80
    end

    test "without a context the delay is simply absent, not invented" do
      fields = TestExecutor.execution_match_fields(%{match_type: :compiled}, 55)

      refute Map.has_key?(fields.matched_conditions, :response_delay_us)
    end
  end

  describe "execution_total_duration_us/1" do
    # The Duration column shows the total; matching can dominate (a cold
    # compiled-module load) and was previously invisible there.
    alias AlterneraProxyWeb.Tests.ExecutionsTab

    test "sums matching and execution" do
      assert ExecutionsTab.execution_total_duration_us(%{
               matching_duration_us: 1300,
               execution_duration_us: 212
             }) == 1512
    end

    test "treats a missing half as zero" do
      assert ExecutionsTab.execution_total_duration_us(%{
               matching_duration_us: nil,
               execution_duration_us: 212
             }) == 212

      assert ExecutionsTab.execution_total_duration_us(%{
               matching_duration_us: 1300,
               execution_duration_us: nil
             }) == 1300
    end

    test "is nil only when neither part was recorded" do
      assert ExecutionsTab.execution_total_duration_us(%{
               matching_duration_us: nil,
               execution_duration_us: nil
             }) == nil
    end
  end

  describe "mock response delay" do
    # A mock's response_delay_ms is a Process.sleep inside the measured
    # execute window. Left in, it dwarfs the real work (an 80ms delay showed
    # as 81.3ms of "execution"). It is excluded from the timings and shown
    # separately instead.
    alias AlterneraProxyWeb.Tests.ExecutionsTab

    test "the MEASURED sleep is subtracted, not the configured value" do
      # Overshoot must not be billed as work: configured 80ms, actually slept
      # 95ms => 100ms window leaves 5ms of work, not 20ms.
      response = {:ok, %{metadata: %{response_delay_us: 95_000}}}

      assert TestExecutor.subtract_response_delay(100_000, response) == 5_000
    end

    test "floors at zero rather than reporting negative work" do
      response = {:ok, %{metadata: %{response_delay_us: 95_000}}}

      assert TestExecutor.subtract_response_delay(90_000, response) == 0
    end

    test "leaves the window untouched when nothing was slept" do
      assert TestExecutor.subtract_response_delay(1_234, {:ok, %{metadata: %{}}}) == 1_234
      assert TestExecutor.subtract_response_delay(1_234, {:spy_and_continue, %{}}) == 1_234
    end

    test "the slept duration is carried for recording" do
      assert TestExecutor.slept_response_delay_us({:ok, %{metadata: %{response_delay_us: 800}}}) ==
               800

      assert TestExecutor.slept_response_delay_us({:ok, %{metadata: %{}}}) == nil
    end

    test "match_context carries the configured delay for mocks only" do
      assert TestExecutor.match_context(%{match_type: :compiled}, 1, %{response_delay_ms: 80})[
               :response_delay_ms
             ] == 80

      refute Map.has_key?(
               TestExecutor.match_context(%{match_type: :compiled}, 1, %{response_delay_ms: 0}),
               :response_delay_ms
             )

      refute Map.has_key?(
               TestExecutor.match_context(%{match_type: :compiled}, 1),
               :response_delay_ms
             )
    end

    test "the UI reads the measured delay, falling back to the configured one" do
      assert ExecutionsTab.execution_response_delay_us(%{
               matched_conditions: %{"response_delay_us" => 95_000}
             }) == 95_000

      # Rows recorded before the sleep was measured only have the configured ms
      assert ExecutionsTab.execution_response_delay_us(%{
               matched_conditions: %{"response_delay_ms" => 80}
             }) == 80_000

      assert ExecutionsTab.execution_response_delay_us(%{matched_conditions: %{}}) == nil
    end

    test "the test name is snapshotted so a deleted test still renders" do
      # `test_name` on the resource is expr(test.name) through the
      # relationship. A COMPILED module keeps serving a test deleted after
      # compilation, so that calculation resolves to nil and the row showed
      # "Unknown" — the snapshot is what makes it renderable.
      context = TestExecutor.match_context(%{match_type: :compiled}, 1, %{name: "GET /languages"})

      assert TestExecutor.match_context_map(context).test_name == "GET /languages"
    end

    test "a live relationship name wins over the snapshot" do
      execution = %{test_name: "current name", matched_conditions: %{"test_name" => "old name"}}

      assert ExecutionsTab.execution_test_name(execution) == "current name"
    end

    test "the snapshot is used when the test is gone" do
      execution = %{test_name: nil, matched_conditions: %{"test_name" => "deleted test"}}

      assert ExecutionsTab.execution_test_name(execution) == "deleted test"
    end

    test "falls back to Unknown only when neither is available" do
      assert ExecutionsTab.execution_test_name(%{test_name: nil, matched_conditions: %{}}) ==
               "Unknown"
    end

    test "the delay is NOT part of the total duration" do
      execution = %{
        matching_duration_us: 1_300,
        execution_duration_us: 212,
        matched_conditions: %{"response_delay_us" => 80_000}
      }

      assert ExecutionsTab.execution_total_duration_us(execution) == 1_512
    end
  end
end
