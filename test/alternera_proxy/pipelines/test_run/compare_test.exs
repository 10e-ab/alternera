defmodule AlterneraProxy.Pipelines.TestRun.CompareTest do
  # Spec 067 (T020, T022): the snapshot of a run holds for that run; the
  # three assertion types a pipeline test adds; ignored body paths.
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.TestRun.Compare

  @observed %{
    upstream_request: %{
      method: "GET",
      url: "https://erp.example/parts/1?x=1",
      headers: %{"accept" => "application/json"},
      body: ""
    },
    response: %{
      status: 200,
      headers: %{"content-type" => "application/json"},
      body: ~s({"PartNo":"1","at":"2026-10-26T12:00:00Z"})
    },
    answered_by: %{pipeline_id: "p", pipeline_name: "erp", step_id: nil, kind: :forward},
    store_writes: [%{store: "counters", key: "hits", value: 1, ttl_ms: 300_000, deleted: false}]
  }

  test "a snapshot holds for the run it was taken from" do
    assert {:passed, %{failed_count: 0}} = Compare.compare(Compare.snapshot(@observed), @observed)
  end

  test "a body a JSON type labels but that is not JSON compares as text" do
    odd = put_in(@observed, [:response, :body], "ok")
    assert {:passed, _} = Compare.compare(Compare.snapshot(odd), odd)
  end

  test "a snapshot of an answer has no upstream request in it" do
    answered = %{@observed | upstream_request: nil}
    snapshot = Compare.snapshot(answered)

    refute Enum.any?(snapshot["assertions"], &String.starts_with?(&1["type"], "request_"))
    assert {:passed, _} = Compare.compare(snapshot, answered)
  end

  test "a different URL, answering pipeline or write fails, each named" do
    snapshot = Compare.snapshot(@observed)

    changed = %{
      @observed
      | upstream_request: %{@observed.upstream_request | url: "https://erp.example/parts/2"},
        answered_by: %{@observed.answered_by | pipeline_id: "other"},
        store_writes: []
    }

    assert {:failed, _results, failed} = Compare.compare(snapshot, changed)

    assert failed |> Enum.map(& &1.type) |> Enum.sort() ==
             ["answered_by", "request_url", "store_writes"]
  end

  test "an ignored body path is left out of the body comparison" do
    snapshot = Compare.snapshot(@observed)
    later = put_in(@observed, [:response, :body], ~s({"PartNo":"1","at":"2026-10-27T08:00:00Z"}))

    assert {:failed, _results, [%{type: "response_body"}]} = Compare.compare(snapshot, later)
    assert {:passed, _results} = Compare.compare(snapshot, later, ["at"])
  end

  test "store_writes includes checks only the writes listed" do
    assertion = %{
      "type" => "store_writes",
      "operator" => "includes",
      "value" => [%{"store" => "counters", "key" => "hits", "value" => 1, "deleted" => false}]
    }

    extra = %{
      @observed
      | store_writes:
          @observed.store_writes ++ [%{store: "s", key: "k", value: 2, deleted: false}]
    }

    structure = %{"combinator" => "and", "assertions" => [assertion]}

    assert {:passed, _} = Compare.compare(structure, extra)
  end
end
