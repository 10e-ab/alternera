defmodule AlterneraProxy.Proxy.ExchangeMetadataTest do
  @moduledoc """
  The exchange's metadata vocabulary (`Proxy.ExchangeMetadata`, through
  `AlterneraProxy.Metadata`): declared facts only, each merged by its rule,
  and one persisted form that holds only what was set.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.ExchangeMetadata

  describe "put/3" do
    test "refuses a fact the vocabulary does not declare" do
      assert_raise ArgumentError, ~r/not a declared fact/, fn ->
        ExchangeMetadata.put(%ExchangeMetadata{}, :pipelines, [])
      end

      assert_raise ArgumentError, ~r/not a declared fact/, fn ->
        ExchangeMetadata.put(%ExchangeMetadata{}, :secret_stamped, true)
      end
    end

    test "refuses a value outside the fact's type" do
      assert_raise ArgumentError, ~r/does not take/, fn ->
        ExchangeMetadata.put(%ExchangeMetadata{}, :pipelines_applied, "yes")
      end

      assert_raise ArgumentError, ~r/does not take/, fn ->
        ExchangeMetadata.put(%ExchangeMetadata{}, :test_kind, :stub)
      end
    end

    test "a set takes members of its vocabulary only" do
      meta = ExchangeMetadata.add(%ExchangeMetadata{}, :secrets, [:url, :request_headers])
      assert meta.secrets == [:url, :request_headers]

      assert_raise ArgumentError, fn -> ExchangeMetadata.add(meta, :secrets, :cookies) end
      assert_raise ArgumentError, fn -> ExchangeMetadata.add(meta, :answered_by, "pipeline") end
    end

    test "each fact merges by its rule" do
      meta =
        %ExchangeMetadata{}
        |> ExchangeMetadata.add(:secrets, :url)
        |> ExchangeMetadata.add(:secrets, [:request_body, :url])
        |> ExchangeMetadata.put(:test_matching_time_us, 4)
        |> ExchangeMetadata.put(:test_matching_time_us, 6)
        |> ExchangeMetadata.put(:test_matching_mode, :compiled)
        |> ExchangeMetadata.put(:test_matching_mode, :interpreted)
        |> ExchangeMetadata.put(:target_rewritten, true)
        |> ExchangeMetadata.put(:target_rewritten, false)
        |> ExchangeMetadata.put(:answered_by, "pipeline")
        |> ExchangeMetadata.put(:answered_by, "pipeline")

      assert meta.secrets == [:url, :request_body]
      assert meta.test_matching_time_us == 10
      assert meta.test_matching_mode == :interpreted
      assert meta.target_rewritten
      assert meta.answered_by == "pipeline"
    end

    test "a once fact set twice to different values is a programming error" do
      meta = ExchangeMetadata.put(%ExchangeMetadata{}, :answered_by, "pipeline")

      # The enum has one value, so a conflict is a type error first.
      assert_raise ArgumentError, fn -> ExchangeMetadata.put(meta, :answered_by, "mock") end
    end
  end

  describe "facts/1" do
    test "a plain exchange keeps nothing" do
      assert ExchangeMetadata.facts(%ExchangeMetadata{}) == %{}

      plain =
        ExchangeMetadata.from_engine(
          %ExchangeMetadata{},
          %{compiled_pipelines_version: 3, pipeline_evaluation_mode: :compiled},
          []
        )

      assert ExchangeMetadata.facts(plain) == %{}
    end

    test "only the persisted facts that were set, string-keyed" do
      meta =
        %ExchangeMetadata{}
        |> ExchangeMetadata.add(:secrets, [:request_headers, :variables])
        |> ExchangeMetadata.add(:body, :spooled)
        |> ExchangeMetadata.put_test_kind(:mock)
        |> ExchangeMetadata.put(:pipelines_applied, true)

      assert ExchangeMetadata.facts(meta) == %{
               "secrets" => ["request_headers", "variables"],
               "body" => ["spooled"],
               "test_kind" => "mock"
             }

      assert meta |> ExchangeMetadata.facts() |> Jason.encode!() |> Jason.decode!() ==
               ExchangeMetadata.facts(meta)
    end
  end

  describe "get/2" do
    test "reads a struct and a row's map alike, with the atoms back" do
      meta =
        %ExchangeMetadata{}
        |> ExchangeMetadata.add(:secrets, :response_body)
        |> ExchangeMetadata.put_test_kind(:spy)

      row = meta |> ExchangeMetadata.facts() |> Jason.encode!() |> Jason.decode!()

      for source <- [meta, row] do
        assert ExchangeMetadata.get(source, :secrets) == [:response_body]
        assert ExchangeMetadata.get(source, :test_kind) == :spy
        assert ExchangeMetadata.get(source, :body) == []
      end
    end

    test "a row recorded before the column, or without the fact, reads the default" do
      assert ExchangeMetadata.get(%{}, :secrets) == []
      assert ExchangeMetadata.get(nil, :secrets) == []
      assert ExchangeMetadata.get(%{"secrets" => nil}, :test_kind) == nil
    end

    test "a member a later version wrote is left out, not raised on" do
      assert ExchangeMetadata.get(%{"secrets" => ["url", "cookies"]}, :secrets) == [:url]
    end
  end

  describe "the engine's outcome and the runner's exchange" do
    test "from_engine/3 keeps the exchange only when a pipeline applied" do
      tracked = %{pipeline_state: %{secrets: [:url]}, directives: %{timeout_ms: 1000}}

      none = ExchangeMetadata.from_engine(%ExchangeMetadata{}, tracked, [])
      assert none.exchange == nil
      refute none.pipelines_applied
      assert none.directives == %{timeout_ms: 1000}

      applied = ExchangeMetadata.from_engine(%ExchangeMetadata{}, tracked, [%{id: "p"}])
      assert applied.pipelines_applied
      assert applied.pipelines == [%{id: "p"}]
      assert applied.exchange.secrets == [:url]
      assert applied.secrets == [:url]
    end

    test "a second run of the engine replaces its facts" do
      first =
        ExchangeMetadata.from_engine(%ExchangeMetadata{}, %{pipeline_evaluation_time_us: 5}, [])

      second =
        ExchangeMetadata.from_engine(first, %{pipeline_evaluation_time_us: 9}, [%{id: "p"}])

      assert second.pipeline_evaluation_time_us == 9
      assert second.pipelines_applied
    end

    test "update_exchange/2 adds the parts either way, keeps an exchange only where one is" do
      exchange = %{Runner.exchange(nil) | secrets: [:response_headers]}

      without = ExchangeMetadata.update_exchange(%ExchangeMetadata{}, exchange)
      assert without.exchange == nil
      assert without.secrets == [:response_headers]

      held = %ExchangeMetadata{exchange: Runner.exchange(nil)}
      assert ExchangeMetadata.update_exchange(held, exchange).exchange == exchange
    end

    test "merge/2 unions the facts and takes the right-hand state" do
      left =
        %ExchangeMetadata{}
        |> ExchangeMetadata.put(:test_matching_time_us, 3)
        |> ExchangeMetadata.add(:secrets, :url)

      right =
        %ExchangeMetadata{pipelines: [%{id: "p"}]}
        |> ExchangeMetadata.add(:secrets, :request_body)
        |> ExchangeMetadata.put(:pipelines_applied, true)

      merged = ExchangeMetadata.merge(left, right)
      assert merged.test_matching_time_us == 3
      assert merged.secrets == [:url, :request_body]
      assert merged.pipelines_applied
      assert merged.pipelines == [%{id: "p"}]
    end
  end

  describe "Runner.charge_phase/3" do
    test "sums what one phase cost, leaving the others unset" do
      exchange =
        Runner.exchange(nil)
        |> Runner.charge_phase(:response_body, 5)
        |> Runner.charge_phase(:response_body, 7)

      assert exchange.phase_us == %{request_body: nil, response: nil, response_body: 12}
    end
  end

  describe "put_pipeline_time/1" do
    defp applied(steps, window) do
      %ExchangeMetadata{
        pipelines_applied: true,
        pipeline_evaluation_time_us: window,
        pipelines: [%{id: "p", execution_data: %{summary: %{steps: steps}}}]
      }
    end

    test "matching is the engine's window less the request-head steps run in it" do
      meta =
        applied(
          [
            %{phase: :request, time_us: 30, request_body: %{phase: :request_body, time_us: 50}},
            %{phase: :request, time_us: 20, response: %{phase: :response, time_us: 4}},
            %{
              phase: :response,
              time_us: 6,
              response_body: %{phase: :response_body, time_us: 2_889}
            }
          ],
          58
        )
        |> ExchangeMetadata.put_pipeline_time()

      assert meta.pipeline_time == %{
               match: 8,
               request: 100,
               response: 2_899,
               outbound: 0,
               reductions: 0,
               outside_us: nil,
               outside: nil
             }

      assert ExchangeMetadata.facts(meta) == %{
               "pipeline_time" => %{
                 "match" => 8,
                 "request" => 100,
                 "response" => 2_899,
                 "outbound" => 0,
                 "reductions" => 0,
                 "outside_us" => nil,
                 "outside" => nil
               }
             }

      # A row recorded before `outbound`, `reductions` and the work outside
      # the BEAM existed reads them as nil.
      assert ExchangeMetadata.get(
               %{"pipeline_time" => %{"match" => 8, "request" => 100, "response" => 2_899}},
               :pipeline_time
             ) ==
               %{
                 match: 8,
                 request: 100,
                 response: 2_899,
                 outbound: nil,
                 reductions: nil,
                 outside_us: nil,
                 outside: nil
               }
    end

    test "reductions are every phase's steps', called pipelines' included" do
      meta =
        applied(
          [
            %{
              phase: :request,
              time_us: 30,
              reductions: 1_000,
              request_body: %{phase: :request_body, time_us: 5, reductions: 200},
              calls: [%{phase: :request, time_us: 3, reductions: 40}]
            },
            %{
              phase: :response,
              time_us: 6,
              reductions: 300,
              response_body: %{phase: :response_body, time_us: 7, reductions: 4}
            },
            # A step recorded before reductions were counted adds nothing.
            %{phase: :request, time_us: 1}
          ],
          60
        )
        |> ExchangeMetadata.put_pipeline_time()

      assert meta.pipeline_time.reductions == 1_544

      assert [%{id: "p", reductions: 1_544}] = ExchangeMetadata.pipeline_costs(meta)
    end

    test "an inline Async scope's run is flagged so metrics count it apart" do
      meta = applied([%{phase: :request, time_us: 1}], 10)
      assert [%{async?: false}] = ExchangeMetadata.pipeline_costs(meta)

      run = put_in(meta.pipelines, [Map.put(hd(meta.pipelines), :async_by, %{step_id: "a"})])
      assert [%{async?: true}] = ExchangeMetadata.pipeline_costs(run)
    end

    test "each pipeline's costs list the steps its timeouts ended" do
      meta =
        applied(
          [
            %{id: "slow", plugin: "script", phase: :request, time_us: 5, error_type: "timeout"},
            %{id: "fine", plugin: "set", phase: :request, time_us: 1}
          ],
          10
        )

      assert [%{id: "p", timeouts: [%{step_id: "slow", plugin: "script", phase: :request}]}] =
               ExchangeMetadata.pipeline_costs(meta)
    end

    test "a window shorter than its steps' sum reads as no matching time" do
      meta =
        applied([%{phase: :request, time_us: 70}], 60) |> ExchangeMetadata.put_pipeline_time()

      assert meta.pipeline_time == %{
               match: 0,
               request: 70,
               response: 0,
               outbound: 0,
               reductions: 0,
               outside_us: nil,
               outside: nil
             }
    end

    test "a phase the door timed counts whole, in place of its steps' own time" do
      meta =
        applied(
          [
            %{phase: :request, time_us: 30, request_body: %{phase: :request_body, time_us: 50}},
            %{phase: :response, time_us: 6, response_body: %{phase: :response_body, time_us: 70}}
          ],
          40
        )
        |> ExchangeMetadata.put_exchange(
          Runner.exchange(nil)
          |> Runner.charge_phase(:request_body, 400)
          |> Runner.charge_phase(:response, 20)
        )
        |> ExchangeMetadata.put_pipeline_time()

      # The response body ran without a span (streamed): its steps' time.
      assert meta.pipeline_time == %{
               match: 10,
               request: 430,
               response: 90,
               outbound: 0,
               reductions: 0,
               outside_us: nil,
               outside: nil
             }

      assert meta.pipeline_phase_us == %{request_body: 400, response: 20, response_body: nil}
      refute Map.has_key?(ExchangeMetadata.facts(meta), "pipeline_phase_us")
    end

    test "nothing when no pipeline applied" do
      meta = ExchangeMetadata.put_pipeline_time(%ExchangeMetadata{pipeline_evaluation_time_us: 9})
      assert meta.pipeline_time == nil
      assert ExchangeMetadata.facts(meta) == %{}
    end
  end
end
