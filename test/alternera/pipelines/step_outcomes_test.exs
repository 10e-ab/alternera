defmodule Alternera.Pipelines.StepOutcomesTest do
  @moduledoc """
  The response head and the bodies run after `Pipelines.Engine` built each
  applied pipeline's execution data. `StepOutcomes.record/3` folds a later
  phase's outcomes into the entry of the node they belong to (by `path`),
  appends the nodes the request phase never visited (an On send
  step), and a failed step marks the execution as failed, unless the
  request phase already did.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.StepOutcomes

  defp pipeline(id, steps, success \\ true, error \\ nil) do
    %{
      id: id,
      execution_data: %{
        summary: %{format: 2, steps: steps},
        success: success,
        error_message: error
      }
    }
  end

  # An entry the request phase recorded for the step at `on_receive/<index>`.
  defp request_step(index, plugin),
    do: %{
      path: "on_receive/#{index}",
      section: :on_receive,
      plugin: plugin,
      outcome: :applied,
      summary: %{}
    }

  defp outcome(path, plugin, outcome, error \\ nil),
    do: %{path: path, plugin: plugin, outcome: outcome, summary: %{}, error: error}

  describe "record_body_index/2" do
    test "puts the exchange's body index on every execution" do
      exchange = %{body_index: %{request: %{setting: "always", built: "json"}}}

      recorded =
        [pipeline("a", []), Map.put(pipeline("b", []), :response_body_index, "off")]
        |> StepOutcomes.record_body_index(exchange)

      # The response side ran no body phase: the pipelines' setting, and so.
      expected = %{
        request: %{setting: "always", built: "json"},
        response: %{setting: "off", built: "no_body_steps"}
      }

      assert Enum.map(recorded, & &1.execution_data.summary.body_index) == [expected, expected]
    end

    test "an exchange with no body phase, or none held, records both sides' settings" do
      [recorded] = StepOutcomes.record_body_index([pipeline("a", [])], nil)

      assert recorded.execution_data.summary.body_index == %{
               request: %{setting: "auto", built: "no_body_steps"},
               response: %{setting: "auto", built: "no_body_steps"}
             }
    end

    test "a pipeline without execution data is left as it is" do
      assert StepOutcomes.record_body_index([%{id: "a"}], nil) == [%{id: "a"}]
    end
  end

  describe "deferred execution data" do
    # A request phase of three steps: one that ran, one that waits for the
    # body, and a call; then a body phase and a response phase.
    @request_outcomes [
      %{
        id: "a",
        path: "before/0",
        plugin: "rewrite",
        phase: :request,
        outcome: :applied,
        summary: %{},
        error: nil,
        time_us: 10,
        reductions: 100,
        description: "not recorded"
      },
      %{id: "b", path: "before/1", plugin: "transform", phase: :request, outcome: :skipped},
      %{
        id: "c",
        path: "before/2",
        plugin: "call",
        phase: :request,
        outcome: :called,
        time_us: 0,
        summary: %{outbound_us: 7},
        calls: [
          %{path: "before/0", phase: :request, outcome: :applied, time_us: 5, reductions: 50}
        ]
      }
    ]
    @body_outcomes [
      %{
        id: "b",
        path: "before/1",
        plugin: "transform",
        phase: :request_body,
        outcome: :failed,
        error: "too slow",
        error_type: "timeout",
        time_us: 30,
        reductions: 300,
        outside_us: 4,
        outside: ["wasm"]
      }
    ]
    @response_outcomes [
      %{
        id: "d",
        path: "after/0",
        plugin: "rewrite",
        phase: :response,
        outcome: :applied,
        time_us: 20,
        reductions: 200,
        vars: %{"v" => %{"k" => 1}}
      }
    ]

    defp through_phases(pipeline) do
      [pipeline]
      |> StepOutcomes.record(:request_body, %{"p" => @body_outcomes})
      |> StepOutcomes.record(:response, %{"p" => @response_outcomes})
    end

    defp deferred do
      pipeline = "p" |> pipeline([]) |> Map.put(:step_outcomes, @request_outcomes)
      through_phases(%{pipeline | execution_data: StepOutcomes.defer(pipeline.execution_data)})
    end

    defp built do
      "p"
      |> pipeline(Enum.map(@request_outcomes, &StepOutcomes.summary/1))
      |> Map.put(:step_outcomes, @request_outcomes)
      |> through_phases()
    end

    test "builds the entries that recording each phase at once gives" do
      assert [%{execution_data: %{summary: %{steps: []}}}] = deferred()
      assert StepOutcomes.build(deferred()) == built()

      assert [
               %{id: "a"},
               %{id: "b", outcome: :failed, request_body: %{error_type: "timeout"}},
               %{id: "c", calls: [_call]},
               %{id: "d", vars: %{"v" => %{"k" => 1}}}
             ] = hd(StepOutcomes.build(deferred())).execution_data.summary.steps
    end

    test "holds a later phase's large values cut, as an entry does" do
      large = %{"v" => String.duplicate("x", 200_000)}
      call = %{path: "before/0", phase: :request_body, outcome: :applied, outputs: large}
      outcome = %{path: "before/1", plugin: "script", phase: :request_body, outcome: :applied}
      outcome = Map.merge(outcome, %{vars: large, calls: [call]})

      pipeline = pipeline("p", [])
      data = StepOutcomes.defer(pipeline.execution_data)
      outcomes = %{"p" => [outcome]}

      [held] =
        StepOutcomes.record([%{pipeline | execution_data: data}], :request_body, outcomes)

      assert [{:request_body, [%{vars: vars, calls: [%{outputs: outputs}]}]}] =
               held.execution_data.deferred

      assert %{"v" => %{"$cut" => true, "bytes" => 200_000}} = vars
      assert %{"v" => %{"$cut" => true}} = outputs

      assert StepOutcomes.build([held]) ==
               StepOutcomes.record([pipeline], :request_body, outcomes)
    end

    test "is built once, by the recording's first step with the pipelines" do
      assert StepOutcomes.build(built()) == built()

      assert StepOutcomes.record_body_index(deferred(), nil) ==
               StepOutcomes.record_body_index(built(), nil)

      assert [%{id: "p", execution_data: data}] = Engine.execution_rows(deferred())
      assert data == hd(built()).execution_data
    end

    test "gives the metrics what the entries give, and marks a failure at once" do
      assert StepOutcomes.costs(deferred()) == StepOutcomes.costs(built())

      assert %{
               time: %{request: 15, request_body: 30, response: 20},
               outbound: 7,
               reductions: 650,
               outside: %{us: 4, kinds: ["wasm"]}
             } = StepOutcomes.costs(deferred())

      assert StepOutcomes.timeouts(deferred()) == [
               %{step_id: "b", plugin: "transform", phase: :request_body}
             ]

      assert StepOutcomes.timeouts(built()) == StepOutcomes.timeouts(deferred())

      assert [%{execution_data: %{success: false, error_message: "step b (transform, " <> _}}] =
               deferred()
    end

    test "gives the metrics what the entries give for a Choice and a Try the body phase ran" do
      # The head phase leaves both as placeholders; the body phase decides
      # them and runs the steps in them, one of which times out.
      head =
        for {path, type} <- [{"before/0", :choice}, {"before/1", :try}] do
          %{path: path, type: type, plugin: nil, phase: :request, outcome: :skipped, summary: %{}}
        end

      step = %{plugin: "script", phase: :request_body, summary: %{outbound_us: 3}}

      body = [
        %{path: "before/0", type: :choice, plugin: nil, phase: :request_body, outcome: :applied}
        |> Map.merge(%{branch: 1, branch_name: "large"}),
        Map.merge(step, %{id: "in", path: "before/0/1/0", outcome: :applied})
        |> Map.merge(%{time_us: 40, reductions: 400}),
        %{path: "before/1", type: :try, plugin: nil, phase: :request_body, outcome: :applied}
        |> Map.put(:caught, "timeout"),
        Map.merge(step, %{id: "slow", path: "before/1/try/0", outcome: :failed})
        |> Map.merge(%{error: "too slow", error_type: "timeout", time_us: 60, reductions: 600})
      ]

      record = &StepOutcomes.record([&1], :request_body, %{"p" => body})
      pipeline = "p" |> pipeline([]) |> Map.put(:step_outcomes, head)
      deferred = record.(Map.update!(pipeline, :execution_data, &StepOutcomes.defer/1))
      steps = Enum.map(head, &StepOutcomes.summary/1)
      built = record.(put_in(pipeline.execution_data.summary.steps, steps))

      assert StepOutcomes.build(deferred) == built
      assert StepOutcomes.costs(deferred) == StepOutcomes.costs(built)
      assert StepOutcomes.timeouts(deferred) == StepOutcomes.timeouts(built)

      assert %{time: %{request_body: 100}, outbound: 6, reductions: 1000} =
               StepOutcomes.costs(deferred)

      assert [%{step_id: "slow", phase: :request_body}] = StepOutcomes.timeouts(deferred)

      assert [%{outcome: :applied, branch: 1}, %{outcome: :applied, caught: "timeout"} | _] =
               hd(built).execution_data.summary.steps
    end
  end

  test "puts each outcome on the entry with its path" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "configuration"), request_step(1, "transform")])],
        :request_body,
        %{"p" => [outcome("on_receive/1", "transform", :applied)]}
      )

    [first, second] = recorded.execution_data.summary.steps
    refute Map.has_key?(first, :request_body)
    assert second.request_body == %{outcome: :applied, summary: %{}}
    assert recorded.execution_data.success
  end

  # F46: the head phase records a step that runs in a body phase as
  # `:skipped` and nothing more.
  defp placeholder(index, plugin),
    do: %{request_step(index, plugin) | outcome: :skipped}

  test "a body phase's outcome replaces the head phase's placeholder" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [placeholder(0, "validate_api"), placeholder(1, "transform")])],
        :request_body,
        %{
          "p" => [
            outcome("on_receive/0", "validate_api", :applied),
            outcome("on_receive/1", "transform", :failed, "boom")
          ]
        }
      )

    assert [
             %{outcome: :applied, request_body: %{outcome: :applied}},
             %{outcome: :failed, request_body: %{outcome: :failed, error: "boom"}} = failed
           ] = recorded.execution_data.summary.steps

    # The error stays on the phase's sub-entry alone.
    refute Map.has_key?(failed, :error)
  end

  test "a choice's branch comes with its body phase's outcome" do
    later =
      outcome("on_receive/0", nil, :branched)
      |> Map.merge(%{branch: 1, branch_name: "bad file"})

    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [placeholder(0, nil)])],
        :request_body,
        %{"p" => [later]}
      )

    assert [%{outcome: :branched, branch: 1, branch_name: "bad file"}] =
             recorded.execution_data.summary.steps
  end

  test "a head phase's own skip, or a body phase's skip, keeps the entry's outcome; a failure replaces it" do
    reasoned = %{placeholder(0, "transform") | summary: %{reason: "disabled by configuration"}}

    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [reasoned, placeholder(1, "transform"), request_step(2, "transform")])],
        :request_body,
        %{
          "p" => [
            outcome("on_receive/0", "transform", :applied),
            outcome("on_receive/1", "transform", :skipped),
            outcome("on_receive/2", "transform", :failed, "boom")
          ]
        }
      )

    assert [%{outcome: :skipped}, %{outcome: :skipped}, %{outcome: :failed}] =
             recorded.execution_data.summary.steps
  end

  test "a head run a Configuration step left out gives way to the body run's outcome" do
    left_out = %{
      placeholder(0, "validate_api")
      | summary: %{
          reason: "a Configuration step set request_check to skip_head",
          left_out: "head"
        }
    }

    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [left_out])],
        :request_body,
        %{"p" => [outcome("on_receive/0", "validate_api", :applied)]}
      )

    assert [%{outcome: :applied, request_body: %{outcome: :applied}}] =
             recorded.execution_data.summary.steps
  end

  test "a node the request phase did not visit gets an entry of its own" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "configuration")])],
        :response,
        %{"p" => [Map.put(outcome("on_send/0", "transform", :applied), :id, "t1")]}
      )

    assert [
             %{path: "on_receive/0"},
             %{path: "on_send/0", id: "t1", plugin: "transform", outcome: :applied}
           ] = recorded.execution_data.summary.steps
  end

  test "a failed step fails the execution with its error" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "transform")])],
        :request_body,
        %{"p" => [outcome("on_receive/0", "transform", :failed, "boom")]}
      )

    assert %{success: false, error_message: "step transform (request_body): boom"} =
             recorded.execution_data

    assert [%{request_body: %{outcome: :failed, error: "boom"}}] =
             recorded.execution_data.summary.steps
  end

  test "a failed step with an id names it in the error" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "configuration")])],
        :response,
        %{
          "p" => [
            Map.put(outcome("on_send/0", "transform", :failed, "boom"), :id, "transform-1")
          ]
        }
      )

    assert recorded.execution_data.error_message ==
             "step transform-1 (transform, response): boom"
  end

  test "an earlier request-phase failure keeps its message" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "transform")], false, "step transform: first")],
        :request_body,
        %{"p" => [outcome("on_receive/0", "transform", :failed, "second")]}
      )

    assert recorded.execution_data.error_message == "step transform: first"
  end

  test "pipelines are found by id or by the compiled payload's pipeline_id" do
    compiled =
      %{pipeline("c", [request_step(0, "transform")]) | id: nil} |> Map.put(:pipeline_id, "c")

    [recorded] =
      StepOutcomes.record([compiled], :request_body, %{
        "c" => [outcome("on_receive/0", "transform", :applied)]
      })

    assert [%{request_body: %{outcome: :applied}}] = recorded.execution_data.summary.steps
  end

  test "pipelines without outcomes or without execution data are left alone" do
    untouched = pipeline("other", [request_step(0, "transform")])
    no_data = %{id: "p", on_receive: []}

    assert [^untouched, ^no_data] =
             StepOutcomes.record(
               [untouched, no_data],
               :response,
               %{"p" => [outcome("on_receive/0", "transform", :applied)]}
             )

    assert StepOutcomes.record([untouched], :response, %{}) == [untouched]
  end

  test "summary/1 keeps the node's id, path, section and phase" do
    outcome = %{
      id: "s1",
      path: "on_receive/0/branch:0/1",
      section: :on_receive,
      phase: :request,
      plugin: "rewrite",
      outcome: :applied,
      summary: %{changed: true},
      error: nil
    }

    assert StepOutcomes.summary(outcome) == %{
             id: "s1",
             path: "on_receive/0/branch:0/1",
             section: :on_receive,
             phase: :request,
             plugin: "rewrite",
             outcome: :applied,
             summary: %{changed: true}
           }
  end

  describe "step_time/1" do
    test "adds up every step's time by the phase it ran in, calls included" do
      steps = [
        # A request step that ran again on the response head and the body.
        %{
          path: "on_receive/0",
          phase: :request,
          time_us: 5,
          response: %{phase: :response, outcome: :applied, time_us: 7},
          response_body: %{phase: :response_body, outcome: :streamed, time_us: 2_000}
        },
        # A call step charges nothing itself; the steps it called do.
        %{
          path: "on_receive/1",
          phase: :request,
          time_us: 0,
          calls: [
            %{path: "on_receive/0", phase: :request, time_us: 11},
            %{
              path: "on_receive/1",
              phase: :request,
              time_us: 3,
              calls: [%{phase: :request, time_us: 1}]
            }
          ]
        },
        %{
          path: "on_receive/2",
          phase: :request,
          request_body: %{phase: :request_body, time_us: 40}
        },
        # An On send step, and a container, which records no time.
        %{path: "on_send/0", phase: :response, time_us: 9},
        %{path: "on_receive/3", phase: :request, type: :choice}
      ]

      other = pipeline("q", [%{path: "on_receive/0", phase: :request, time_us: 100}])

      assert StepOutcomes.step_time([pipeline("p", steps), other, %{id: "no data"}]) == %{
               request: 120,
               request_body: 40,
               response: 16,
               response_body: 2_000
             }
    end

    test "no pipelines, no time" do
      assert StepOutcomes.step_time([]) ==
               %{request: 0, request_body: 0, response: 0, response_body: 0}
    end
  end

  describe "outbound_time/1" do
    test "adds up the steps' waits on calls, a called pipeline's Request included" do
      steps = [
        %{path: "on_receive/0", phase: :request, time_us: 300, summary: %{outbound_us: 250}},
        # A Call step is no outbound call; the Request in the pipeline it
        # called is.
        %{
          path: "on_receive/1",
          phase: :request,
          time_us: 0,
          calls: [%{phase: :request, time_us: 90, summary: %{outbound_us: 80}}]
        },
        # A failed Request, then the same step on the response head.
        %{
          path: "on_receive/2",
          phase: :request,
          outcome: :failed,
          summary: %{outbound_us: 7},
          response: %{phase: :response, summary: %{outbound_us: 3}}
        },
        %{path: "on_send/0", phase: :response, time_us: 9, summary: %{changed: true}}
      ]

      other =
        pipeline("q", [%{path: "on_receive/0", phase: :request, summary: %{outbound_us: 10}}])

      assert StepOutcomes.outbound_time([pipeline("p", steps), other, %{id: "no data"}]) == 350
    end

    test "no calls, no outbound time" do
      assert StepOutcomes.outbound_time([]) == 0
      assert StepOutcomes.outbound_time([pipeline("p", [%{phase: :request, time_us: 5}])]) == 0
    end
  end

  describe "costs/1" do
    # One walk gives every figure: time by phase, the outbound part of it and
    # the reductions, the later phases' entries and nested calls included.
    test "sums time, outbound time and reductions over the same entries" do
      steps = [
        %{
          path: "on_receive/0",
          phase: :request,
          time_us: 30,
          reductions: 1_000,
          summary: %{outbound_us: 20},
          response_body: %{
            phase: :response_body,
            time_us: 70,
            reductions: 400,
            calls: [%{phase: :response_body, time_us: 5, reductions: 50}]
          }
        },
        %{
          path: "on_receive/1",
          phase: :request,
          time_us: 0,
          reductions: 0,
          calls: [
            %{phase: :request, time_us: 9, reductions: 300, summary: %{outbound_us: 6}}
          ]
        },
        # Recorded before steps counted reductions.
        %{path: "on_send/0", phase: :response, time_us: 4}
      ]

      assert StepOutcomes.costs([pipeline("p", steps), %{id: "no data"}]) == %{
               time: %{request: 39, request_body: 0, response: 4, response_body: 75},
               outbound: 26,
               reductions: 1_750,
               outside: nil
             }

      assert StepOutcomes.total_reductions([pipeline("p", steps)]) == 1_750
    end

    test "no pipelines, nothing spent" do
      assert StepOutcomes.costs([]) == %{
               time: %{request: 0, request_body: 0, response: 0, response_body: 0},
               outbound: 0,
               reductions: 0,
               outside: nil
             }
    end

    # Work outside the BEAM (`Plugin.Provisional.Reductions.add_outside/2`)
    # is summed like the reductions it is missing from, its names merged.
    test "sums the work outside the BEAM and merges what ran it" do
      steps = [
        %{
          path: "on_receive/0",
          phase: :request,
          reductions: 100,
          outside_us: 1_200,
          outside: ["WebAssembly"],
          response: %{phase: :response, reductions: 10, outside_us: 300, outside: ["WebAssembly"]}
        },
        %{
          path: "on_receive/1",
          phase: :request,
          reductions: 0,
          calls: [
            %{phase: :request, reductions: 5, outside_us: 40, outside: ["Camel host"]}
          ]
        },
        %{path: "on_send/0", phase: :response, reductions: 7}
      ]

      assert %{reductions: 122, outside: %{us: 1_540, kinds: ["Camel host", "WebAssembly"]}} =
               StepOutcomes.costs([pipeline("p", steps)])

      assert StepOutcomes.costs([pipeline("p", [%{phase: :request, reductions: 3}])]).outside ==
               nil
    end
  end

  describe "timeouts/1" do
    test "lists each outcome a step's timeout ended, a later phase's under the step's id" do
      steps = [
        %{
          id: "slow",
          plugin: "script",
          path: "on_receive/0",
          phase: :request,
          error_type: "timeout"
        },
        %{
          id: "check",
          plugin: "validate",
          path: "on_send/0",
          phase: :response,
          outcome: :applied,
          response_body: %{phase: :response_body, error_type: "timeout"},
          # A called pipeline's steps are that pipeline's.
          calls: [%{id: "inner", plugin: "script", phase: :request, error_type: "timeout"}]
        },
        # The pipeline's budget, not the step's timeout.
        %{
          id: "late",
          plugin: "script",
          path: "on_receive/1",
          phase: :request,
          error_type: "deadline"
        },
        %{id: "ok", plugin: "set", path: "on_receive/2", phase: :request, outcome: :applied}
      ]

      assert StepOutcomes.timeouts([pipeline("p", steps), %{id: "no data"}]) == [
               %{step_id: "slow", plugin: "script", phase: :request},
               %{step_id: "check", plugin: "validate", phase: :response_body}
             ]
    end

    test "none without outcomes" do
      assert StepOutcomes.timeouts([]) == []
      assert StepOutcomes.timeouts([pipeline("p", [])]) == []
    end
  end

  test "summary/1 keeps the step's time" do
    outcome = %{
      path: "on_receive/0",
      phase: :request,
      plugin: "rewrite",
      outcome: :applied,
      time_us: 12
    }

    assert StepOutcomes.summary(outcome).time_us == 12
  end
end
