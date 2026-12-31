defmodule AlterneraWeb.SimulationRunLive.ResultTest do
  @moduledoc "A run's stored numbers as the figures, rows, words and bars of its page."
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.Termination
  alias AlterneraWeb.SimulationRunLive.Chart
  alias AlterneraWeb.SimulationRunLive.Result

  @row %{"id" => "a", "rate" => 10, "per" => "second", "volume" => 1, "method" => "GET"}

  defp run(attrs \\ %{}) do
    {setup, attrs} = Map.pop(attrs, :setup, %{})

    Map.merge(
      %{
        id: "0199aaaa-0000-7000-8000-000000000001",
        status: :running,
        stop_reason: nil,
        started_at: ~U[2026-12-01 13:02:20.000000Z],
        finished_at: nil,
        totals: %{},
        series: [],
        setup: Map.merge(%{"duration_seconds" => 600, "sent" => [@row], "answers" => []}, setup)
      },
      attrs
    )
  end

  defp tile(run, id), do: Enum.find(Result.tiles(run, "Ends 14:12"), &(&1.id == id))

  defp points(range, fields, width \\ 1),
    do: for(n <- range, do: Map.merge(%{"second" => n * width, "seconds" => width}, fields))

  describe "the figures" do
    test "a run that goes" do
      run =
        run(%{
          totals: %{"elapsed_s" => 315, "planned" => 6200, "sent" => 3100, "failed" => 10},
          series: points(0..157, %{"sent" => 20}, 2)
        })

      assert %{value: "5 of 10 minutes", detail: "Ends 14:12"} = tile(run, "time")

      assert %{label: "Sent so far", value: "3,100 of 6,200", detail: "10 failed"} =
               tile(run, "sent")

      assert %{label: "Rate now", value: "10 a second", detail: "Planned 10 a second"} =
               tile(run, "rate")
    end

    test "a run that ended before its time" do
      run =
        run(%{
          status: :failing,
          totals: %{"elapsed_s" => 18, "planned" => 6000, "sent" => 186, "not_sent" => 4}
        })

      assert %{value: "18 seconds of 10 minutes"} = tile(run, "time")
      assert %{label: "Sent", detail: "None failed, 4 not sent"} = tile(run, "sent")
      assert %{label: "Average rate", value: "10.3 a second"} = tile(run, "rate")
    end

    test "the requests a run skipped are said beside the failed, and only when there are any" do
      totals = %{"elapsed_s" => 18, "planned" => 6000, "sent" => 186}

      assert %{detail: "None failed, 2 skipped"} =
               tile(run(%{totals: Map.put(totals, "skipped", 2)}), "sent")

      assert %{detail: "3 failed, 4 not sent, 1,200 skipped"} =
               tile(
                 run(%{
                   totals: Map.merge(totals, %{"failed" => 3, "not_sent" => 4, "skipped" => 1200})
                 }),
                 "sent"
               )

      # A run from before the count, and one that skipped nothing.
      assert %{detail: "None failed"} = tile(run(%{totals: totals}), "sent")

      assert %{detail: "None failed"} =
               tile(run(%{totals: Map.put(totals, "skipped", 0)}), "sent")
    end

    test "a run that only skipped requests is not behind" do
      skipped = %{"late_p95_ms" => 2, "planned" => 600, "sent" => 400, "skipped" => 200}
      run = run(%{totals: %{"skipped" => 200, "rows" => [skipped]}})

      assert %{value: "On time", detail: "95 of 100 left within 2 ms of their time"} =
               Result.pace(run)

      # Nothing of the row left at all: every request was skipped.
      none = %{"planned" => 600, "sent" => 0, "skipped" => 600}
      assert %{value: "–"} = Result.pace(run(%{totals: %{"rows" => [none]}}))
    end

    test "a run that has only begun, and one whose last answers came after its time" do
      assert %{value: "0 seconds of 10 minutes"} = tile(run(), "time")
      assert %{value: "0 of 6,000", detail: "None failed"} = tile(run(), "sent")
      assert %{value: "–"} = tile(run(), "rate")
      assert %{value: "–", detail: "Nothing has left"} = tile(run(), "pace")

      late = run(%{status: :finished, totals: %{"elapsed_s" => 604, "sent" => 6000}})
      assert %{value: "10 of 10 minutes"} = tile(late, "time")
      assert %{value: "10 a second"} = tile(late, "rate")
    end

    test "the rate now leaves out the step that is not over, and looks further back in a slow run" do
      series = points(0..19, %{"sent" => 10}) ++ [%{"second" => 20, "seconds" => 1, "sent" => 1}]
      assert Result.rate_now(run(%{totals: %{"elapsed_s" => 20}, series: series})) == 10.0

      slow = %{@row | "rate" => 12, "per" => "minute"}
      series = for n <- 0..100//5, do: %{"second" => n, "seconds" => 1, "sent" => 1}

      run = run(%{totals: %{"elapsed_s" => 103}, series: series, setup: %{"sent" => [slow]}})
      assert Result.rate_now(run) == 0.2
    end

    test "the pace is the latest row's, and behind when requests never left" do
      rows = fn rows -> run(%{totals: %{"rows" => rows}}) end

      assert %{value: "On time", detail: "95 of 100 left within 100 ms of their time"} =
               Result.pace(rows.([%{"late_p95_ms" => 2.1}, %{"late_p95_ms" => 100}]))

      assert %{value: "Behind"} = Result.pace(rows.([%{"late_p95_ms" => 101}]))

      behind = %{"late_p95_ms" => 2, "not_sent" => 1200, "problems" => %{"Behind." => 1200}}

      assert %{
               value: "Behind",
               detail: "95 of 100 left within 2 ms of their time, 1,200 never left"
             } =
               Result.pace(rows.([behind]))

      # Not sent for another reason: a pipeline that failed is not late.
      failed = %{
        "late_p95_ms" => 2,
        "not_sent" => 3,
        "problems" => %{"The pipeline failed." => 3}
      }

      assert %{value: "On time"} = Result.pace(rows.([failed]))
    end
  end

  describe "where it was sent from" do
    defp from(node, fields \\ %{}),
      do:
        Map.merge(%{"node" => node, "load_node" => true, "sent" => 5, "lost_at_s" => nil}, fields)

    test "is not said of a run the proxy node sent, or of one from before load nodes" do
      assert Result.sent_from(run()) == []
      assert Result.sent_from(run(%{totals: %{"sent_from" => []}})) == []

      own = from("alternera@10.0.0.1", %{"load_node" => false})
      assert Result.sent_from(run(%{totals: %{"sent_from" => [own]}})) == []
    end

    test "a row for each node, sending while the run goes and done after it" do
      totals = %{"sent_from" => [from("load1@10.0.0.5"), from("load2@10.0.0.6", %{"sent" => 9})]}

      assert [
               %{dom_id: "simulation-run-sent-from-0", node: "load1@10.0.0.5", sent: 5},
               %{dom_id: "simulation-run-sent-from-1", node: "load2@10.0.0.6", sent: 9}
             ] = rows = Result.sent_from(run(%{totals: totals}))

      assert Enum.map(rows, & &1.state) == [:sending, :sending]

      over = Result.sent_from(run(%{totals: totals, status: :finished}))
      assert Enum.map(over, & &1.state) == [:done, :done]
    end

    test "a lost node says the second it was lost at, while the run goes too" do
      totals = %{
        "sent_from" => [from("load1@10.0.0.5", %{"lost_at_s" => 42}), from("load2@10.0.0.6")]
      }

      assert [%{state: {:lost, 42}}, %{state: :sending}] =
               Result.sent_from(run(%{totals: totals}))
    end
  end

  describe "why it ended" do
    test "by itself, with the most common failure" do
      run =
        run(%{
          status: :failing,
          stop_reason: "61% of the last ten seconds' requests failed.",
          totals: %{
            "rows" => [
              %{
                "statuses" => %{"503" => 30, "200" => 500},
                "problems" => %{"No answer in time." => 40}
              },
              %{"statuses" => %{"503" => 23}}
            ]
          }
        })

      assert Result.ending(run) ==
               {"Stopped by itself: 61% of the last ten seconds' requests failed",
                "The most common failure: 53 answered 503 Service Unavailable."}
    end

    test "a restart is said, a person's Stop is not" do
      assert {"Interrupted: the node it ran on stopped", _} =
               Result.ending(
                 run(%{status: :interrupted, stop_reason: "The node it ran on stopped."})
               )

      assert {"Stopped: the simulation was deleted", _} =
               Result.ending(run(%{status: :stopped, stop_reason: "The simulation was deleted."}))

      assert Result.ending(run(%{status: :stopped, stop_reason: "Stopped by Kim."})) == nil
      assert Result.ending(run(%{status: :finished})) == nil
      assert Result.ending(run()) == nil
    end
  end

  test "the recorder's holds, with their minutes" do
    totals = %{"held_by_recorder" => [%{"held_ms" => 1000}, %{"held_ms" => 200}]}

    held = fn seconds ->
      for s <- seconds, do: %{"second" => s, "seconds" => 2, "recorder_held_ms" => 5}
    end

    assert Result.recorder(run()) == nil

    assert Result.recorder(run(%{totals: totals})) ==
             "The recorder held connections back for 1.2 seconds"

    assert Result.recorder(run(%{totals: totals, series: held.([182, 190])})) =~ "in minute 4"

    assert Result.recorder(run(%{totals: totals, series: held.([10, 182])})) =~
             "between minutes 1 and 4"
  end

  describe "what was sent" do
    test "in the setup's order, with Volume 0 and failures in words" do
      sent = [
        Map.merge(@row, %{"id" => "b", "name" => "Create order"}),
        Map.merge(@row, %{"volume" => 0, "name" => "Create invoice"})
      ]

      totals = %{
        "rows" => [
          %{
            "id" => "b",
            "planned" => 6000,
            "sent" => 100,
            "failed" => 13,
            "statuses" => %{"429" => 10, "799" => 1, "200" => 87},
            "problems" => %{"No answer in time." => 2, "Behind." => 5},
            "sent_to" => [%{"method" => "POST", "host" => "orders.example.com", "calls" => 100}],
            "led_to" => [
              %{
                "answered_by" => "real",
                "method" => "GET",
                "host" => "erp.example.com",
                "calls" => 5,
                "failed" => 2,
                "refused" => %{"simulation_host" => 2},
                "statuses" => %{"200" => 3}
              },
              %{
                "answered_by" => "rest",
                "method" => "",
                "host" => "",
                "calls" => 9,
                "failed" => 0
              }
            ]
          }
        ]
      }

      answers = [%{"id" => "real", "answer" => "real", "host_pattern" => nil}]
      run = run(%{totals: totals, setup: %{"sent" => sent, "answers" => answers}})

      assert [create, invoice] = Result.sent(run)

      assert create.target == "POST orders.example.com"
      assert create.narrow == %{"methods" => "POST", "url" => "orders.example.com"}

      assert create.notes == [
               "10 answered 429 Too Many Requests",
               "2 failed: No answer in time",
               "1 answered 799",
               "5 not sent: the run was behind"
             ]

      assert [
               %{target: "Other calls", by: "Mock", calls: 9, notes: []},
               %{target: "GET erp.example.com", by: "Real system", notes: [refused]}
             ] = create.led_to

      assert refused == "2 refused: the host is not allowed"

      assert %{name: "Create invoice", target: "GET", planned: 0, sent: 0, narrow: narrow} =
               invoice

      assert invoice.notes == ["Volume ×0, not sent"]
      assert narrow == %{}
    end

    test "a row says the requests it skipped, after its failures and before those left out" do
      row = %{
        "id" => "a",
        "planned" => 6000,
        "sent" => 100,
        "failed" => 2,
        "skipped" => 1200,
        "left_out" => 3,
        "problems" => %{"No answer in time." => 2, "Behind." => 5}
      }

      assert [%{notes: notes, failed: 2}] = Result.sent(run(%{totals: %{"rows" => [row]}}))

      assert notes == [
               "2 failed: No answer in time",
               "5 not sent: the run was behind",
               "1,200 skipped: the request they depend on failed",
               "3 left out: they cannot be sent as they are"
             ]

      only = %{"id" => "a", "sent" => 100, "skipped" => 1}

      assert [%{notes: ["1 skipped: the request they depend on failed"]}] =
               Result.sent(run(%{totals: %{"rows" => [only]}}))

      # A run from before the count, and a row that skipped nothing.
      for row <- [%{"id" => "a", "sent" => 100}, %{"id" => "a", "sent" => 100, "skipped" => 0}] do
        assert [%{notes: []}] = Result.sent(run(%{totals: %{"rows" => [row]}}))
      end
    end

    test "a row whose requests went to several hosts is narrowed by what they share" do
      calls =
        for {h, n} <- [{"a.example.com", 1}, {"b.example.com", 5}],
            do: %{"method" => "GET", "host" => h, "calls" => n}

      run = run(%{totals: %{"rows" => [%{"id" => "a", "sent_to" => calls}]}})

      assert [%{target: "GET b.example.com and 1 other", narrow: %{"methods" => "GET"} = narrow}] =
               Result.sent(run)

      refute Map.has_key?(narrow, "url")
      assert [%{opens: "Show this run’s GET requests in the monitor"}] = Result.sent(run)
    end

    test "every refusal of the simulator is said in words of its own" do
      for reason <- Termination.reasons(), "simulation_" <> _ = text <- [to_string(reason)] do
        refute Result.refusal(text) =~ "simulation"
      end
    end
  end

  describe "what answered" do
    setup do
      rules = [
        %{"id" => "mock", "answer" => "mock", "host_pattern" => "*.example.com"},
        %{
          "id" => "erp",
          "answer" => "real",
          "host_pattern" => "erp.example.com",
          "conditions" => %{"all" => [%{}]}
        },
        %{"id" => "all", "answer" => "real", "host_pattern" => "*.example.com"}
      ]

      totals = %{
        "answers" => [
          %{"answered_by" => "erp", "calls" => 7, "failed" => 1, "statuses" => %{"500" => 1}},
          %{
            "answered_by" => "nothing",
            "calls" => 2,
            "failed" => 2,
            "refused" => %{"simulation_no_answer" => 2}
          }
        ],
        "calls" => [%{"answered_by" => "erp", "method" => "GET", "host" => "erp.example.com"}],
        "held_hosts" => [
          %{"answered_by" => "all", "name" => "erp.example.com", "held" => 3, "held_ms" => 90},
          %{"answered_by" => "erp", "name" => "erp.example.com", "held" => 14, "held_ms" => 2100},
          %{"answered_by" => "erp", "name" => "inside.example.net", "held" => 1, "held_ms" => 40}
        ]
      }

      %{run: run(%{totals: totals, setup: %{"answers" => rules, "rest_mocks" => ["m"]}})}
    end

    test "a row per rule and for what no rule answered", %{run: run} do
      assert [
               %{rule: "*.example.com", by: "Mock", calls: 0, notes: [], conditions: nil},
               %{
                 rule: "erp.example.com",
                 by: "Real system",
                 calls: 7,
                 conditions: "With conditions"
               } = erp,
               %{
                 rule: "*.example.com",
                 by: "Real system",
                 notes: ["Held back 3 times, 90 ms in all"]
               },
               %{rule: "Everything else", by: "Mock"},
               %{rule: "No rule", by: "Nothing", notes: ["2 refused: nothing answers them"]}
             ] = Result.answers(run)

      assert erp.notes == [
               "Held back 14 times, 2.1 seconds in all",
               "Held back 1 time at inside.example.net, 40 ms in all",
               "1 answered 500 Internal Server Error"
             ]
    end

    test "is filtered by rule and host, and by failures", %{run: run} do
      rows = Result.answers(run)
      assert length(Result.filter_answers(rows, "", false)) == 5
      assert [%{rule: "erp.example.com"}] = Result.filter_answers(rows, " ERP ", false)
      assert [%{calls: 7}, %{calls: 2}] = Result.filter_answers(rows, "", true)
    end
  end

  describe "a run that played a recorded window" do
    setup do
      window = %{
        "from" => "2026-11-30T09:00:00Z",
        "to" => "2026-11-30T10:00:00Z",
        "requests" => 5220,
        "calls" => 9000,
        "playback_speed" => 4.0,
        "repeat" => 3,
        "rest_volume" => 1.0,
        "rest_answer" => "recorded",
        "rest_time_factor" => 1.0
      }

      sent = [
        %{
          "id" => "shop",
          "kind" => "recorded",
          "host_pattern" => "*.shop.example",
          "conditions" => [%{"type" => "method", "value" => "POST"}],
          "volume" => 2
        },
        %{"id" => "off", "kind" => "recorded", "host_pattern" => nil, "volume" => 0}
      ]

      answers = [
        %{
          "id" => "erp",
          "answer" => "recorded",
          "host_pattern" => "erp.example",
          "time_factor" => 2
        },
        %{
          "id" => "fast",
          "answer" => "recorded",
          "host_pattern" => "fast.example",
          "time_factor" => 0
        }
      ]

      totals = %{
        "elapsed_s" => 1000,
        "planned" => 2700,
        "sent" => 2000,
        "left_out" => 12,
        "loaded_late" => 3,
        "window_unread" => true,
        "rows" => [
          %{
            "id" => "shop",
            "planned" => 1800,
            "sent" => 1500,
            "left_out" => 12,
            "p50_ms" => 60.0,
            "p95_ms" => 200.0,
            "recorded_p50_ms" => 40.0,
            "recorded_p95_ms" => 300.0,
            "late_p95_ms" => 2.0,
            "led_to" => [
              %{
                "answered_by" => "erp",
                "method" => "GET",
                "host" => "erp.example",
                "calls" => 1500,
                "p50_ms" => 20.0,
                "recorded_p50_ms" => 30.0
              }
            ]
          },
          %{
            "id" => "rest",
            "planned" => 900,
            "sent" => 500,
            "p50_ms" => 10.0,
            "p95_ms" => 20.0,
            "recorded_p50_ms" => 10.0,
            "recorded_p95_ms" => 20.0
          }
        ],
        "answers" => [
          %{
            "answered_by" => "erp",
            "calls" => 1500,
            "failed" => 4,
            "recorded" => 1496,
            "missed" => 4,
            "maybe_mismatched" => 7,
            "refused" => %{"simulation_no_recording" => 4}
          },
          %{"answered_by" => "rest", "calls" => 30, "recorded" => 30, "missed" => 0}
        ]
      }

      setup = %{
        "duration_seconds" => 2700,
        "window" => window,
        "sent" => sent,
        "answers" => answers
      }

      %{run: run(%{totals: totals, setup: setup})}
    end

    test "says which pass it is in and how fast it plays", %{run: run} do
      assert Result.playback(run) == "Pass 2 of 3. Playback ×4"

      assert Result.playback(put_in(run.setup["window"]["playback_speed"], 1.0)) ==
               "Pass 2 of 3. Playback as recorded"

      over = %{run | totals: %{"elapsed_s" => 2700}, status: :finished}
      assert Result.playback(over) =~ "Pass 3 of 3"
      assert Result.playback(run()) == nil
      assert Result.window(run()) == nil
    end

    test "the rate is what was read of the window, and the pace says what came late", %{run: run} do
      # 2,700 requests were planned in the 1,000 seconds so far.
      assert Result.planned_per_second(run) == 2.7
      assert %{detail: "The recording gave 2.7 a second"} = tile(run, "rate")
      assert %{detail: detail} = tile(run, "pace")
      assert detail =~ "3 requests were handed over late by the loader"

      assert %{unread?: true} = Result.loader(run)
      assert Result.loader(run()) == %{unread?: false, late: nil}
    end

    test "names its rows by what they match, with the recorded times beside", %{run: run} do
      assert [shop, off, rest] = Result.sent(run)

      assert %{
               name: "Recorded requests to *.shop.example, with conditions",
               planned: 1800,
               p50_ms: 60.0,
               recorded_p50_ms: 40.0,
               recorded_p95_ms: 300.0,
               slower?: true
             } = shop

      assert shop.notes == ["12 left out: they cannot be sent as they are"]
      assert [%{by: "Recorded answers", recorded_p50_ms: 30.0, slower?: false}] = shop.led_to

      assert %{name: "Recorded requests to Any host", planned: 0, notes: ["Volume ×0, not sent"]} =
               off

      assert %{id: "rest", name: "Everything else", planned: 900, sent: 500, slower?: false} =
               rest

      assert [%{id: "shop"}] = Result.filter_sent(Result.sent(run), "", false, true)
      assert length(Result.filter_sent(Result.sent(run), "", false)) == 3

      # Nothing of the window fell to Everything else, and its Volume was 0.
      none = put_in(run.setup["window"]["rest_volume"], 0)
      none = %{none | totals: %{"rows" => []}}
      assert [%{id: "shop"}, %{id: "off"}] = Result.sent(none)
    end

    test "says how the recording answered", %{run: run} do
      assert [erp, fast, rest] = Result.answers(run)

      assert %{rule: "erp.example", by: "Recorded answers", calls: 1500} = erp

      assert erp.notes == [
               "×2 the recorded time",
               "4 calls had no recorded answer",
               "7 answered by their position, which may differ from the recording",
               "4 refused: the recording has no answer for them"
             ]

      assert %{by: "Recorded answers", notes: ["Answers at once"]} = fast

      assert %{rule: "Everything else", by: "Recorded answers"} = rest
      assert rest.notes == ["As recorded", "Every call had a recorded answer"]

      mocks = put_in(run.setup["window"]["rest_answer"], "mock")
      assert %{by: "Mock", notes: []} = List.last(Result.answers(mocks))
    end
  end

  test "a row is found by its name, its host and the hosts it led to" do
    row = %{
      name: "Create order",
      hosts: ["shop.example.com"],
      failed: 0,
      after_failed: 0,
      led_to: [%{hosts: ["erp.example.com"], failed: 1}]
    }

    quiet = %{name: "Ping", hosts: [], failed: 0, after_failed: 0, led_to: []}
    after_failed = %{quiet | name: "Pay", after_failed: 2}

    for text <- ["create", "SHOP", "erp"],
        do: assert([^row] = Result.filter_sent([row, quiet], text, false))

    assert [^row, ^after_failed] = Result.filter_sent([row, quiet, after_failed], "", true)
    assert [] = Result.filter_sent([row, quiet], "none", false)
  end

  describe "the chart" do
    test "merges a run's points into at most sixty bars as wide as the planned time" do
      run = run(%{series: points(0..299, %{"sent" => 20, "failed" => 1}, 2)})
      chart = Chart.build(run)

      assert chart.title == "Requests sent every 10 seconds"
      assert length(chart.bars) == 60
      assert hd(chart.bars) == %{from: 0, to: 10, sent: 100, failed: 5}
      assert chart.planned == 100.0
      assert chart.max == 100
    end

    test "a day's run and a second's" do
      day =
        run(%{
          setup: %{"duration_seconds" => 86_400},
          series: points(0..299, %{"sent" => 1}, 288)
        })

      assert %{title: "Requests sent every 24 minutes", bars: bars} = Chart.build(day)
      assert length(bars) == 60

      second =
        run(%{
          setup: %{"duration_seconds" => 1},
          series: points(0..3, %{"sent" => 0, "failed" => 1})
        })

      assert %{title: "Requests sent every second", bars: [%{from: 0, to: 1, failed: 4}]} =
               Chart.build(second)
    end

    test "the axis ends at a round number that can be halved" do
      for {highest, max} <- [
            {0, 2},
            {2, 2},
            {3, 4},
            {9.5, 10},
            {11, 12},
            {103, 120},
            {1000, 1000},
            {4100, 6000}
          ] do
        assert Chart.round_up(highest) == max
      end
    end
  end

  describe "the monitor's address" do
    test "names the run and its own time once it is over" do
      run = run(%{status: :finished, finished_at: ~U[2026-12-01 13:12:21.000000Z]})

      path =
        Result.monitor_path(run, "Europe/Paris", %{"methods" => "GET", "url" => "a.example.com"})

      assert %URI{path: "/monitor", query: query} = URI.parse(path)

      assert URI.decode_query(query) == %{
               "monitor_tab" => "http",
               "simulation" => run.id,
               "time_range" => "custom",
               "date_from" => "2026-12-01T14:02",
               "date_to" => "2026-12-01T14:13",
               "methods" => "GET",
               "url" => "a.example.com"
             }
    end

    test "follows a run that goes, with a range that holds all of it" do
      for {seconds, range} <- [{600, "60"}, {3600, "480"}, {36_000, "1440"}, {86_400, "4320"}] do
        path = Result.monitor_path(run(%{setup: %{"duration_seconds" => seconds}}), "UTC")
        assert path =~ "time_range=#{range}"
      end
    end
  end
end
