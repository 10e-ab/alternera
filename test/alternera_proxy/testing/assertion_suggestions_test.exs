defmodule AlterneraProxy.Testing.AssertionSuggestionsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.AssertionSuggestions, as: Suggestions

  @run %{
    upstream_request: %{
      method: "GET",
      url: "http://a.example/parts?id=1",
      headers: %{"accept" => "*/*", "authorization" => "Bearer x"},
      body: nil
    },
    response: %{
      status: 201,
      headers: %{"content-type" => "application/json", "set-cookie" => "s=1", "date" => "now"},
      body: ~s({"id":7,"nested":{"name":"x"},"secret":"[REDACTED]","list":[1]})
    },
    answered_by: %{kind: :forward, pipeline_id: "p"},
    pipeline_steps: %{
      "p" => [
        %{
          id: "s",
          outcome: :applied,
          phase: :request,
          summary: %{status: 200, token: "[REDACTED]", exchange_id: "x", output: %{ok: true}}
        }
      ]
    }
  }

  @step %{kind: :step, pipeline_id: "p", step_id: "s", plugin: "script", upstream?: false}
  @upstream %{kind: :step, pipeline_id: "p", step_id: "up", plugin: "upstream", upstream?: true}

  defp data(run \\ @run, draft \\ %{}, exchange \\ nil),
    do: Suggestions.data(%{run: run, draft: draft, exchange: exchange, masked: false})

  defp labels(suggestions), do: Enum.map(suggestions, & &1.label)

  describe "sources" do
    test "the run first, then the recording, then the exchange" do
      draft = %{
        "input" => %{"method" => "PUT", "url" => "http://b/", "headers" => [], "body" => ""},
        "stubs" => [%{"kind" => "upstream", "status_code" => 404}]
      }

      assert %{response_source: :run, request_source: :run} = data(@run, draft)
      assert %{response_source: :recorded, request_source: :recorded} = data(nil, draft)

      assert %{response_source: :exchange, response: %{status: 500}} =
               data(nil, %{}, %{status_code: 500, response_headers: %{}})
    end

    test "a masked viewer gets nothing" do
      known = Suggestions.data(%{run: @run, draft: %{}, exchange: nil, masked: true})

      assert Suggestions.suggestions(%{kind: :response}, known, []) == []

      assert Suggestions.prefill(%{"type" => "status_code", "operator" => "equals"}, known)[
               "value"
             ] == nil

      assert Suggestions.fields(@step, known) == []
    end
  end

  describe "suggestions" do
    test "Response: status, plain headers, top-level JSON, no credentials or redacted" do
      labels = %{kind: :response} |> Suggestions.suggestions(data(), []) |> labels()

      assert "Status: 201" in labels
      assert "content-type: application/json" in labels
      assert "$.id: 7" in labels

      refute Enum.any?(
               labels,
               &(&1 =~ "cookie" or &1 =~ "date" or &1 =~ "secret" or &1 =~ "nested")
             )
    end

    test "Upstream: Called, URL, headers but no authorization" do
      labels = @upstream |> Suggestions.suggestions(data(), []) |> labels()

      assert "Called exactly 1" in labels
      assert "URL: http://a.example/parts?id=1" in labels
      refute Enum.any?(labels, &(&1 =~ "authorization"))
    end

    test "a step: Called, and what it recorded beyond its message, in words" do
      labels = @step |> Suggestions.suggestions(data(), []) |> labels()

      assert labels == ["Called exactly 1", "Output ok: true"]
    end

    test "what is already asserted is not suggested" do
      existing = [%{"type" => "status_code", "operator" => "less_than", "value" => "500"}]
      labels = %{kind: :response} |> Suggestions.suggestions(data(), existing) |> labels()
      refute "Status: 201" in labels
    end
  end

  describe "a step's spy" do
    @spy %{
      side: :response,
      phase: :response_body,
      input: %{status: 200, headers: %{}, body: ~s({"temp":11.2,"keep":1})},
      output: %{
        status: 200,
        headers: %{},
        body: ~s({"temp":12.5,"keep":1,"token":"[REDACTED]"})
      }
    }

    @row %{
      "type" => "step_output",
      "pipeline_id" => "p",
      "step_id" => "s",
      "side" => "response",
      "part" => "json",
      "path" => "$.temp",
      "operator" => "equals",
      "value" => ""
    }

    test "spy_mismatch gives both sides and the paths to ignore" do
      run = data(spied(put_in(@spy, [:output, :body], ~s({"temp":12.5,"keep":1}))))
      row = %{@row | "part" => "body", "path" => "", "value" => ~s({"temp":1,"keep":1})}

      assert %{actual: ~s({"temp":12.5,"keep":1}), paths: ["$.temp"]} =
               Suggestions.spy_mismatch(row, run)

      assert %{paths: []} = Suggestions.spy_mismatch(Map.put(row, "ignore_fields", "$.temp"), run)
      assert Suggestions.spy_mismatch(%{row | "value" => ~s({"temp":12.5,"keep":1})}, run) == nil
      assert Suggestions.spy_mismatch(%{row | "operator" => "contains"}, run) == nil
    end

    test "spy_mismatch shows nothing of a body holding a redacted value" do
      row = %{@row | "part" => "body", "path" => "", "value" => "x"}
      assert Suggestions.spy_mismatch(row, data(spied())) == nil
    end

    defp spied(spy \\ @spy) do
      %{@run | pipeline_steps: %{"p" => [%{id: "s", outcome: :applied, summary: %{}, spy: spy}]}}
    end

    test "offers what the step changed first, before Called" do
      assert [
               "Output $.temp equals 12.5",
               "Output $.keep equals 1",
               "Input $.temp equals 11.2",
               "Input $.keep equals 1",
               "Called exactly 1" | _rest
             ] = @step |> Suggestions.suggestions(data(spied()), []) |> labels()
    end

    test "never offers what is redacted, and fills a row with what was recorded" do
      labels = @step |> Suggestions.suggestions(data(spied()), []) |> labels()
      refute Enum.any?(labels, &(&1 =~ "token"))

      assert %{"value" => "12.5"} = Suggestions.prefill(@row, data(spied()))
      assert %{"value" => ""} = Suggestions.prefill(%{@row | "path" => "$.token"}, data(spied()))
    end

    test "a head phase offers the headers that changed, never a credential's" do
      spy = %{
        side: :request,
        phase: :request,
        input: %{method: "GET", url: "http://a/", headers: %{"a" => "1"}, body: nil},
        output: %{
          method: "GET",
          url: "http://a/",
          headers: %{"a" => "1", "b" => "2", "authorization" => "x"},
          body: nil
        }
      }

      labels = @step |> Suggestions.suggestions(data(spied(spy)), []) |> labels()
      assert "Output b equals 2" in labels
      refute Enum.any?(labels, &(&1 =~ "authorization"))
    end

    test "a masked viewer gets nothing recorded" do
      masked = Suggestions.data(%{run: spied(), draft: %{}, exchange: nil, masked: true})

      assert Suggestions.spy_recorded(@row, masked) == nil
      assert %{paths: [], values: []} = Suggestions.spy_completions(@row, masked)
      assert Suggestions.suggestions(@step, masked, []) == []
    end

    test "a view passes through `shown` first" do
      known =
        Suggestions.data(%{
          run: spied(),
          draft: %{},
          exchange: nil,
          masked: false,
          shown: &Map.put(&1, :body, ~s({"temp":"[REDACTED]"}))
        })

      assert Suggestions.spy_recorded(@row, known) == nil
    end

    test "completes paths from the recorded value, and points a new row at it" do
      assert %{paths: paths, values: ["12.5"]} = Suggestions.spy_completions(@row, data(spied()))
      assert "$.temp" in paths

      fresh = Map.put(@row, "path", "")
      assert %{"path" => "$.temp"} = Suggestions.first_spy(fresh, @step, data(spied()))
    end
  end

  describe "a step's result" do
    test "leaves out timings, which no later run repeats" do
      run = %{
        @run
        | pipeline_steps: %{
            "p" => [%{id: "s", outcome: :applied, summary: %{time_us: 132, status: 200}}]
          }
      }

      step = %{@step | plugin: "request"}

      assert ["status"] =
               run |> data() |> then(&Suggestions.fields(step, &1)) |> Enum.map(& &1.field)
    end
  end

  describe "prefill and refill" do
    test "a row is filled with what was recorded, a redacted value is not" do
      fill = &Suggestions.prefill(&1, data())

      assert %{"value" => "201"} = fill.(%{"type" => "status_code", "operator" => "equals"})

      assert %{"value" => "x"} =
               fill.(%{
                 "type" => "response_body",
                 "operator" => "json_path_equals",
                 "path" => "$.nested.name"
               })

      redacted = %{
        "type" => "response_body",
        "operator" => "json_path_equals",
        "path" => "$.secret",
        "value" => ""
      }

      assert fill.(redacted) == redacted

      called = %{
        "type" => "step_called",
        "operator" => "exactly",
        "pipeline_id" => "p",
        "step_id" => "s"
      }

      assert %{"value" => 1} = fill.(called)
    end

    test "body equals is filled with the whole body recorded, as it was" do
      body = ~s({"id":7,"name":"x"})
      run = put_in(@run, [:response, :body], body)
      equals = %{"type" => "response_body", "operator" => "equals", "value" => ""}

      assert %{"value" => ^body} = Suggestions.prefill(equals, data(run))

      contains = %{equals | "operator" => "contains"}
      assert Suggestions.prefill(contains, data(run)) == contains

      # A body with a redacted part is not offered.
      assert Suggestions.prefill(equals, data()) == equals

      sent = put_in(@run, [:upstream_request, :body], "a=1")

      assert %{"value" => "a=1"} =
               Suggestions.prefill(%{equals | "type" => "request_body"}, data(sent))

      tree = &%{"assertions" => [&1], "groups" => []}
      status = %{"id" => "a", "type" => "status_code", "operator" => "equals", "value" => "201"}

      assert %{"assertions" => [%{"value" => ^body}]} =
               Suggestions.refill(tree.(Map.merge(status, equals)), tree.(status), data(run))
    end

    test "a changed field fills again unless the value was edited" do
      row = %{
        "id" => "a",
        "type" => "response_header",
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "application/json"
      }

      tree = &%{"assertions" => [&1], "groups" => []}
      renamed = %{row | "header_name" => "date"}

      assert %{"assertions" => [%{"value" => "now"}]} =
               Suggestions.refill(tree.(renamed), tree.(row), data())

      edited = %{row | "value" => "mine"}
      renamed = %{edited | "header_name" => "date"}

      assert %{"assertions" => [%{"value" => "mine"}]} =
               Suggestions.refill(tree.(renamed), tree.(edited), data())
    end
  end

  describe "completions" do
    test "names and values, bounded, tolerating a body that is not JSON" do
      known = data()
      completions = Suggestions.completions(known)

      assert "content-type" in completions.response_header_names
      assert completions.response_header_values["set-cookie"] == []
      assert "$.nested.name" in completions.response_body_paths.jsonpath
      assert completions.response_body_paths.values["$.secret"] == []
      assert completions.query_param_names == ["id"]

      big = Jason.encode!(Map.new(1..200, &{"k#{&1}", &1}))
      assert length(Suggestions.json_leaves(big)) == 50
      assert Suggestions.json_leaves("not json") == []
      assert Suggestions.json_leaves(String.duplicate("a", 300_000)) == []
    end
  end
end
