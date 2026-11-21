defmodule AlterneraProxy.Pipelines.RecordedCallsTest do
  @moduledoc """
  `RecordedCalls.fold_phases/1`: a Call step's later-phase `calls` folded
  into its own `calls` by path, a repeated path matched in order, and a
  second fold changing nothing.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.RecordedCalls

  test "a later phase's step joins the request phase's entry, a new one is appended" do
    entry = %{
      "id" => "call",
      "calls" => [%{"id" => "a", "path" => "before/0", "outcome" => "ok"}],
      "request_body" => %{
        "calls" => [
          %{"id" => "a", "path" => "before/0", "outcome" => "failed", "error" => "bad"},
          %{"id" => "b", "path" => "before/1", "outcome" => "ok"}
        ]
      }
    }

    assert [a, b] = entry |> RecordedCalls.fold_phases() |> RecordedCalls.nested()
    assert a["outcome"] == "ok"
    assert a["request_body"] == %{"outcome" => "failed", "error" => "bad"}
    assert b["id"] == "b"
  end

  test "a path that is there twice takes the phase's entries in order" do
    entry = %{
      calls: [
        %{id: "a", path: "before/0", outcome: :ok, n: 1},
        %{id: "a", path: "before/0", outcome: :ok, n: 2}
      ],
      response_body: %{
        calls: [
          %{id: "a", path: "before/0", outcome: :failed, n: 1},
          %{id: "a", path: "before/0", outcome: :ok, n: 2}
        ]
      }
    }

    assert [first, second] = entry |> RecordedCalls.fold_phases() |> RecordedCalls.nested()
    assert first.response_body == %{outcome: :failed, n: 1}
    assert second.response_body == %{outcome: :ok, n: 2}
  end

  test "folding a folded entry again changes nothing" do
    entry = %{
      calls: [%{id: "a", path: "before/0", outcome: :ok}],
      request_body: %{
        calls: [
          %{id: "a", path: "before/0", outcome: :ok},
          %{id: "b", outcome: :ok},
          %{id: "c", path: "before/2", outcome: :ok}
        ]
      }
    }

    once = RecordedCalls.fold_phases(entry)
    assert length(RecordedCalls.nested(once)) == 3
    assert RecordedCalls.fold_phases(once) == once
  end

  test "an Async step's entry is a call only where its pipeline ran at the step" do
    live = %{plugin: "async", outcome: "started", summary: %{pipeline_id: "p"}}
    refute RecordedCalls.call?(live)
    assert RecordedCalls.call?(put_in(live, [:summary, :dry_run], true))
    # An inline scope's dry run names no pipeline: its steps are the holder's.
    refute RecordedCalls.call?(%{live | summary: %{inline: true, dry_run: true}})
  end
end
