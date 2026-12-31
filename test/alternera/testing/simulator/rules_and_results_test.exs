defmodule Alternera.Testing.Simulator.RulesAndResultsTest do
  @moduledoc "The simulator's pure parts: rows as they are stored, the rule a request falls under, and the sums."
  use ExUnit.Case, async: true

  alias Alternera.Testing.Simulation.Rows
  alias Alternera.Testing.Simulator.Counts
  alias Alternera.Testing.Simulator.Results
  alias Alternera.Testing.Simulator.Rules

  @id Ecto.UUID.generate()

  defp send_row(attrs) do
    Map.merge(
      %{"id" => "a", "saved_request_id" => @id, "rate" => 3, "per" => "minute", "volume" => 2},
      attrs
    )
  end

  describe "Rows" do
    test "the Volume multiplies the rate" do
      assert Rows.per_second(send_row(%{})) == 0.1
      assert Rows.per_second(send_row(%{"volume" => 0})) == 0.0
      assert Rows.per_second(send_row(%{"per" => "second", "volume" => 0.5})) == 1.5
    end

    test "say which row cannot be stored, and why" do
      assert Rows.check(:send_rows, [send_row(%{})]) == :ok

      for {attrs, words} <- [
            {%{"rate" => 0}, "above 0"},
            {%{"per" => "day"}, "per second, minute or hour"},
            {%{"volume" => -1}, "volume"},
            {%{"saved_request_id" => nil}, "saved request"}
          ] do
        assert {:error, "row 1: " <> message} = Rows.check(:send_rows, [send_row(attrs)])
        assert message =~ words
      end

      assert {:error, "two rows" <> _} = Rows.check(:send_rows, [send_row(%{}), send_row(%{})])
    end

    test "a rule needs a mock or the real system, and reads no body" do
      real = %{"id" => "r", "answer" => "real", "host_pattern" => "*.erp.example"}
      assert Rows.check(:answer_rules, [real]) == :ok

      for {rule, words} <- [
            {%{"id" => "m", "answer" => "mock"}, "needs a mock"},
            {%{real | "answer" => "tape"}, "mock, real or recorded"},
            {%{real | "id" => "rest"}, "needs an id"},
            {Map.put(real, "conditions", [%{"type" => "request_body", "value" => "x"}]), "body"}
          ] do
        assert {:error, message} = Rows.check(:answer_rules, [rule])
        assert message =~ words
      end
    end

    test "a rule's conditions are ones the matcher can read" do
      check = &Rows.check(:answer_rules, [%{"id" => "r", "answer" => "real", "conditions" => &1}])

      for conditions <- [
            "x",
            [1],
            5,
            [%{"value" => "GET"}],
            [%{"type" => "method", "value" => nil}],
            [%{"type" => "method", "value" => 5}],
            [%{"type" => "method", "value" => []}],
            [%{"type" => "method", "value" => ["GET", nil]}],
            [%{"type" => "protocol", "value" => 1}],
            [%{"type" => "header", "name" => 7, "value" => "x"}],
            %{"0" => %{"type" => "path", "value" => %{}}}
          ] do
        assert check.(conditions) == {:error, "row 1: the conditions are not readable"}
      end

      for conditions <- [
            nil,
            [],
            [%{"type" => "method", "value" => ["GET", "PUT"]}],
            [%{"type" => "port", "value" => 8080}],
            [%{"type" => "boolean", "field" => "ssl", "value" => true}],
            %{"0" => %{"type" => "header", "pattern" => "x-a", "operator" => "exists"}}
          ] do
        assert check.(conditions) == :ok
      end
    end
  end

  test "a condition no request could meet is not stored, and says why" do
    for {condition, words} <- [
          {%{"type" => "path", "operator" => "equals", "pattern" => ""}, "needs a value"},
          {%{"type" => "url", "operator" => "contains", "pattern" => " "}, "needs a value"},
          {%{"type" => "port", "value" => ""}, "needs a value"},
          {%{"type" => "client_ip", "pattern" => ""}, "needs a value"},
          {%{"type" => "client", "value" => ""}, "needs a value"},
          {%{"type" => "client_group", "value" => ""}, "needs a value"},
          {%{"type" => "client_scope", "value" => ""}, "needs a value"},
          {%{"type" => "header", "pattern" => "", "operator" => "exists"}, "needs a name"},
          {%{"type" => "query", "pattern" => "", "operator" => "exists"}, "needs a name"},
          {%{"type" => "path", "operator" => "regex", "pattern" => "("}, "cannot be read"},
          {%{"type" => "client", "value" => "Kim"}, "must be the id"},
          {%{"type" => "key_exchange", "field" => "upstream", "value" => "post_quantum"},
           "upstream connection"}
        ] do
      assert Rows.condition_error(condition) =~ words
      rule = %{"id" => "r", "answer" => "real", "conditions" => [condition]}

      assert {:error, "row 1: a condition is not finished" <> _} =
               Rows.check(:answer_rules, [rule])
    end

    for condition <- [
          %{"type" => "key_exchange", "field" => "client", "value" => "post_quantum"},
          %{"type" => "header", "pattern" => "x-a", "operator" => "equals", "value" => ""},
          %{"type" => "path", "operator" => "regex", "pattern" => "^/a"}
        ],
        do: assert(Rows.condition_error(condition) == nil)
  end

  test "Rules: the first rule whose host and conditions hold decides, else the rest" do
    rules =
      Rules.compile([
        %{
          "id" => "orders",
          "answer" => "mock",
          "host_pattern" => "api.erp.example",
          "conditions" => [%{"type" => "path", "operator" => "starts_with", "value" => "/orders"}]
        },
        %{"id" => "erp", "answer" => "real", "host_pattern" => "*.erp.example"}
      ])

    request = fn host, path -> %{host: host, path: path, method: "GET", headers: %{}} end

    assert %{id: "orders", answer: :mock} =
             Rules.find(rules, request.("API.erp.example", "/orders/1"))

    assert %{id: "erp", answer: :real} = Rules.find(rules, request.("api.erp.example", "/stock"))
    assert Rules.find(rules, request.("elsewhere.example", "/orders")) == :rest

    assert Enum.filter(~w(GET HEAD OPTIONS TRACE POST PUT PATCH DELETE BREW), &Rules.write?/1) ==
             ~w(POST PUT PATCH DELETE BREW)
  end

  test "Rules: a condition that cannot be read matches nothing" do
    conditions = [%{"type" => "method", "value" => nil}]
    rules = Rules.compile([%{"id" => "bad", "answer" => "real", "conditions" => conditions}])
    request = %{host: "a.example", path: "/", method: "GET", headers: %{}}

    assert Rules.find(rules, request) == :rest
  end

  describe "Results" do
    defp plan(duration_s), do: %{rows: [%{id: "a", per_second: 5.0}], duration_s: duration_s}

    test "add up the nodes' counts, by row, by call and over time" do
      counts = [
        {{0, :sent, "a", :sent}, 2},
        {{0, :sent, "a", :answered}, 1},
        {{0, :sent, "a", :failed}, 1},
        {{1, :call, {"a", false, "erp", "GET", "api.erp.example"}, :calls}, 3},
        {{1, :host, {"erp", "api.erp.example"}, :held}, 1},
        {{1, :host, {"erp", "api.erp.example"}, :held_ms}, 40}
      ]

      results = plan(10) |> Results.new() |> Results.add(counts) |> Results.add(counts)

      assert %{
               "planned" => 50,
               "sent" => 4,
               "failed" => 2,
               "calls" => [%{"answered_by" => "erp", "calls" => 6}],
               "held_hosts" => [
                 %{
                   "name" => "api.erp.example",
                   "answered_by" => "erp",
                   "held" => 2,
                   "held_ms" => 80
                 }
               ]
             } = Results.totals(results, 2)

      assert [%{"second" => 0, "sent" => 4}, %{"second" => 1, "calls" => 6}] =
               Results.series(results)
    end

    test "a call is counted under its send row, its rule and its host at once" do
      counts = [
        {{0, :call, {"a", true, "shop", "POST", "shop.example"}, :calls}, 5},
        {{0, :call, {"a", false, "erp", "GET", "api.erp.example"}, :calls}, 4},
        {{0, :call, {"a", false, "erp", "POST", "api.erp.example"}, :calls}, 1},
        {{0, :call, {"a", false, "erp", "POST", "api.erp.example"}, :failed}, 1},
        {{0, :call, {"b", false, "erp", "GET", "api.erp.example"}, :calls}, 2}
      ]

      rows = for id <- ["a", "b"], do: %{id: id, per_second: 1.0}
      results = Results.new(%{rows: rows, duration_s: 10}) |> Results.add(counts)

      assert %{"rows" => [a, b], "answers" => answers, "calls" => calls} =
               Results.totals(results, 1)

      assert [%{"method" => "POST", "host" => "shop.example", "calls" => 5}] = a["sent_to"]

      assert [%{"method" => "GET", "calls" => 4}, %{"method" => "POST", "calls" => 1}] =
               a["led_to"]

      assert %{"sent_to" => [], "led_to" => [%{"calls" => 2}]} = b

      assert [
               %{"answered_by" => "erp", "calls" => 7, "failed" => 1},
               %{"answered_by" => "shop", "calls" => 5, "failed" => 0}
             ] = answers

      assert Enum.map(calls, &{&1["method"], &1["host"], &1["calls"]}) == [
               {"GET", "api.erp.example", 6},
               {"POST", "api.erp.example", 1},
               {"POST", "shop.example", 5}
             ]
    end

    test "a row keeps a few different problems apart and adds the rest up" do
      counts = for n <- 1..500, do: {{0, :sent, "a", {:problem, "failed for order #{n}"}}, 1}
      long = {{0, :sent, "a", {:problem, String.duplicate("x", 5_000)}}, 1}
      results = plan(10) |> Results.new() |> Results.add([long | counts])

      assert %{"rows" => [%{"problems" => problems}]} = Results.totals(results, 1)
      assert map_size(problems) == 21
      assert problems["Other problems"] == 481
      assert problems |> Map.values() |> Enum.sum() == 501
      assert problems |> Map.keys() |> Enum.map(&String.length/1) |> Enum.max() == 300
    end

    test "a long run keeps at most 300 points" do
      counts = for second <- 0..3599, do: {{second, :sent, "a", :sent}, 1}
      series = plan(3600) |> Results.new() |> Results.add(counts) |> Results.series()
      assert length(series) == 300
      assert series |> Enum.map(& &1["sent"]) |> Enum.sum() == 3600
    end

    test "a few failures are too little to say that a run fails" do
      failed = fn n -> [{{5, :sent, "a", :failed}, n}, {{5, :sent, "a", :answered}, n}] end
      results = Results.new(plan(60))
      assert results |> Results.add(failed.(9)) |> Results.failing(6) == nil
      assert results |> Results.add(failed.(10)) |> Results.failing(6) == {50.0, :seconds}
      # Ten seconds later they are out of the window, and still the last twenty.
      assert results |> Results.add(failed.(10)) |> Results.failing(16) == {50.0, :requests}
    end

    test "a run too slow for twenty requests in ten seconds is judged by its last twenty" do
      counts = for second <- 0..19, do: {{second * 4, :sent, "a", :failed}, 1}
      results = Results.new(plan(600))
      assert results |> Results.add(Enum.take(counts, 19)) |> Results.failing(77) == nil
      assert results |> Results.add(counts) |> Results.failing(81) == {100.0, :requests}
    end

    test "a failure stands in the second its request left, not the one it was known in" do
      counts = [
        {{2, :sent, "a", :sent}, 1},
        {{2, :sent, "a", :failed_of}, 1},
        {{7, :sent, "a", :failed}, 1}
      ]

      results = plan(60) |> Results.new() |> Results.add(counts)
      series = Results.series(results)
      assert %{"sent" => 1, "failed" => 1} = Enum.find(series, &(&1["second"] == 2))
      refute Enum.any?(series, &(&1["second"] == 7 and &1["failed"] > 0))
      assert %{"failed" => 1} = Results.totals(results, 10)
    end

    test "says what became of the values scripts passed on" do
      counts = [
        {{1, :link, "order", :remembered}, 2},
        {{2, :link, "order", :recalled}, 1},
        {{3, :link, "ordr", :fallback}, 3},
        {{2, :sent, "a", :sent}, 1},
        {{2, :sent, "a", :after_failed}, 1},
        {{2, :sent, "a", {:after_problem, "On the answer: no order"}}, 1}
      ]

      totals = plan(60) |> Results.new() |> Results.add(counts) |> Results.totals(10)

      assert [
               %{"name" => "order", "remembered" => 2, "recalled" => 1, "fallback" => 0},
               %{"name" => "ordr", "remembered" => 0, "fallback" => 3}
             ] = Enum.sort_by(totals["links"], & &1["name"])

      # The request was answered: its After section is told apart.
      assert %{"failed" => 0, "after_failed" => 1} = totals

      assert [%{"after_problems" => %{"On the answer: no order" => 1}, "problems" => none}] =
               totals["rows"]

      assert none == %{}
    end
  end

  test "Counts: a percentile is never too low, and at most a fifth too high" do
    times = Enum.to_list(1_000..100_000//500)
    buckets = Enum.frequencies_by(times, &Counts.bucket/1)
    exact = Enum.at(times, ceil(length(times) * 0.95) - 1) / 1000
    read = Counts.percentile(buckets, 0.95)
    assert read >= exact
    assert read <= exact * 1.2
  end
end
