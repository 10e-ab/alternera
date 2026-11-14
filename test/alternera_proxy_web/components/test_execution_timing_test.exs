defmodule AlterneraProxyWeb.Components.TestExecutionTimingTest do
  @moduledoc """
  Every surface that shows a test execution shows the same two numbers:
  MATCHING (finding the test) and EXECUTION (serving a mock / evaluating a
  spy's assertions). They had drifted — the monitor's exchange detail showed
  the execution slice alone under the label "Evaluation time", so a slow match
  looked free, and the Executions tab's detail modal showed no timing at all.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.TestExecutionComponents, as: Timing

  describe "timing_line/1 (monitor exchange detail)" do
    test "shows both halves and the total, not the execution slice alone" do
      html =
        render_component(&Timing.timing_line/1,
          execution: %{matching_duration_us: 712, execution_duration_us: 163}
        )

      assert html =~ "Matching 712 µs"
      assert html =~ "Execution 163 µs"
      assert html =~ "875 µs total test time"
    end

    test "renders nothing when neither half was recorded" do
      html =
        render_component(&Timing.timing_line/1,
          execution: %{matching_duration_us: nil, execution_duration_us: nil}
        )

      refute html =~ "total test time"
    end

    test "a mock's response delay is shown apart from the total" do
      # The delay is deliberate waiting, not proxy cost: it must be visible but
      # must not inflate the total, or an 80ms mock reads as 80ms of work.
      html =
        render_component(&Timing.timing_line/1,
          execution: %{
            matching_duration_us: 300,
            execution_duration_us: 200,
            matched_conditions: %{"response_delay_us" => 80_000}
          }
        )

      assert html =~ "Delay 80 ms"
      assert html =~ "500 µs total test time"
    end

    test "the delay reads as a footnote after the total, not as an addend" do
      # Between Execution and Total it looked like part of the sum, which is
      # exactly what it is not.
      html =
        render_component(&Timing.timing_line/1,
          execution: %{
            matching_duration_us: 569,
            execution_duration_us: 154,
            matched_conditions: %{"response_delay_us" => 201_100}
          }
        )

      [_, after_total] = String.split(html, "total test time", parts: 2)
      assert after_total =~ "Delay 201 ms"
    end
  end

  describe "timing_breakdown/1 (execution details modal)" do
    test "labels each part and the total" do
      html =
        render_component(&Timing.timing_breakdown/1,
          execution: %{matching_duration_us: 1_300, execution_duration_us: 212}
        )

      assert html =~ "Matching:"
      assert html =~ "1.3 ms"
      assert html =~ "Execution:"
      assert html =~ "212 µs"
      assert html =~ "Total:"
      assert html =~ "1.5 ms"
    end

    test "the delay row appears only when there was one" do
      without =
        render_component(&Timing.timing_breakdown/1, execution: %{execution_duration_us: 5})

      refute without =~ "Response Delay:"

      with_delay =
        render_component(&Timing.timing_breakdown/1,
          execution: %{execution_duration_us: 5, matched_conditions: %{"response_delay_ms" => 80}}
        )

      # Rows recorded before the sleep was measured carry only the configured ms
      assert with_delay =~ "Response Delay:"
      assert with_delay =~ "80 ms"
    end

    test "the delay row follows the total" do
      html =
        render_component(&Timing.timing_breakdown/1,
          execution: %{
            matching_duration_us: 569,
            execution_duration_us: 154,
            matched_conditions: %{"response_delay_us" => 201_100}
          }
        )

      [_, after_total] = String.split(html, "Total:", parts: 2)
      assert after_total =~ "Response Delay:"
    end
  end

  describe "total_duration_us/1" do
    test "sums the two halves" do
      assert Timing.total_duration_us(%{matching_duration_us: 1300, execution_duration_us: 212}) ==
               1512
    end

    test "treats a missing half as zero but no-data as nil" do
      assert Timing.total_duration_us(%{matching_duration_us: nil, execution_duration_us: 212}) ==
               212

      assert Timing.total_duration_us(%{matching_duration_us: nil, execution_duration_us: nil}) ==
               nil
    end
  end

  describe "response_body_record/1 (payload for the shared body component)" do
    test "presents the snapshot as the fields body_display looks up" do
      record =
        Timing.response_body_record(%{
          id: "exec-1",
          response_snapshot: %{
            "body" => ~s({"a":1}),
            "headers" => %{"Content-Type" => "application/json"},
            "body_truncated" => false
          }
        })

      # :inline_text is what routes DataMasker to the text branch; without it
      # the component renders an empty body.
      assert record.response_storage_type == :inline_text
      assert record.response_text_body == ~s({"a":1})
      assert record.response_content_type == "application/json"
      assert record.response_body_size == 7
      refute record.response_is_truncated
    end

    test "reads snapshots written with atom keys as well as jsonb string keys" do
      record =
        Timing.response_body_record(%{
          id: "exec-2",
          response_snapshot: %{body: "hi", headers: %{"content-type" => "text/plain"}}
        })

      assert record.response_text_body == "hi"
      assert record.response_content_type == "text/plain"
    end

    test "is nil when the execution captured no body" do
      # Nothing to render, and body_display would need a record regardless.
      assert Timing.response_body_record(%{id: "x", response_snapshot: %{"status_code" => 204}}) ==
               nil

      assert Timing.response_body_record(%{id: "x", response_snapshot: %{"body" => ""}}) == nil
      assert Timing.response_body_record(%{id: "x"}) == nil
    end

    test "carries the truncation flag so the warning can render" do
      record =
        Timing.response_body_record(%{
          id: "exec-3",
          response_snapshot: %{"body" => "partial", "body_truncated" => true}
        })

      assert record.response_is_truncated
    end
  end

  describe "the Executions tab keeps its own names" do
    # The tab's template and tests call these; they delegate here so the three
    # surfaces cannot drift apart again.
    alias AlterneraProxyWeb.Tests.ExecutionsTab

    test "delegates the total and the delay" do
      execution = %{
        matching_duration_us: 1_300,
        execution_duration_us: 212,
        matched_conditions: %{"response_delay_us" => 80_000}
      }

      assert ExecutionsTab.execution_total_duration_us(execution) == 1_512
      assert ExecutionsTab.execution_response_delay_us(execution) == 80_000
    end
  end
end
