defmodule Alternera.Testing.TestDisplayMaskingTest do
  @moduledoc """
  What the tests pages render of an execution and of an update review for a
  viewer who may not see the tenant's recorded values, and what the monitor
  renders of the execution behind an exchange.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.DataMasker
  alias Alternera.SettingsCache
  alias Alternera.Testing.AssertionHelpers
  alias Alternera.Testing.Assertions.Evaluator
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.Components.HttpExchangeComponents
  alias AlterneraWeb.Components.MaskedValue

  @mask DataMasker.mask_value()
  @header "X-Customer-Ref"
  @expected "want-SEKRIT"
  @observed "seen-SEKRIT"
  @card "4111-5555-6666"
  @body ~s({"card": "#{@card}", "note": "lunch"})

  setup do
    tenant =
      create_tenant(%{
        mask_headers: [String.downcase(@header)],
        mask_query_params: ["token"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant, scope: tenant.id}
  end

  defp header_result(id, overrides \\ %{}) do
    Map.merge(
      %{
        "assertion_id" => id,
        "assertion_type" => "request_header",
        "operator" => "equals",
        "passed" => false,
        "expected" => @expected,
        "actual" => @observed,
        "reason" => "Header '#{@header}' has value '#{@observed}' but expected '#{@expected}'"
      },
      overrides
    )
  end

  defp assertions(header_name) do
    %{
      "request" => %{
        "assertions" => [
          %{"id" => "a-1", "type" => "request_header", "header_name" => header_name}
        ]
      }
    }
  end

  describe "assertion_results/2" do
    test "hides what a masked header's assertion expected and observed", %{scope: scope} do
      execution = %{
        test: %{assertions: assertions(@header)},
        assertion_results: %{"failed_count" => 1, "assertions" => [header_result("a-1")]}
      }

      assert %{"failed_count" => 1, "assertions" => [result]} =
               TestDisplayMasking.assertion_results(execution, scope)

      assert result["expected"] == @mask
      assert result["actual"] == @mask

      assert result["reason"] ==
               "Header '#{@header}' has value '#{@mask}' but expected '#{@mask}'"

      assert result["assertion_id"] == "a-1"
    end

    test "shows the results of a header the tenant does not mask", %{scope: scope} do
      result =
        header_result("a-1", %{
          "reason" => "Header 'Accept' has value '#{@observed}' but expected '#{@expected}'"
        })

      execution = %{
        test: %{assertions: assertions("Accept")},
        assertion_results: [result]
      }

      assert TestDisplayMasking.assertion_results(execution, scope) == [result]
    end

    test "hides a header result whose assertion cannot be found", %{scope: scope} do
      for test <- [nil, %Ash.NotLoaded{}, %{assertions: assertions(@header)}] do
        execution = %{test: test, assertion_results: [header_result("gone")]}

        assert [%{"actual" => @mask, "expected" => @mask}] =
                 TestDisplayMasking.assertion_results(execution, scope)
      end
    end

    test "masks the bodies of a body result, in a group and with atom keys", %{scope: scope} do
      execution = %{
        test: nil,
        assertion_results: %{
          "assertions" => [],
          "groups" => [
            %{
              "assertions" => [
                %{
                  assertion_type: "response_body",
                  operator: "equals",
                  passed: false,
                  expected: @body,
                  actual: %{"card" => @card, "note" => "dinner"},
                  reason: "Body differs: #{@body}"
                }
              ]
            }
          ]
        }
      }

      assert %{"groups" => [%{"assertions" => [result]}]} =
               TestDisplayMasking.assertion_results(execution, scope)

      assert result.expected == DataMasker.mask_body(@body, scope)
      refute result.expected =~ @card
      refute result.actual =~ @card
      assert result.actual =~ "dinner"
      refute result.reason =~ @card
    end

    test "returns what is stored under :unmasked" do
      execution = %{test: nil, assertion_results: [header_result("a-1")]}
      assert TestDisplayMasking.assertion_results(execution, :unmasked) == [header_result("a-1")]
    end
  end

  test "failure_reason/2 drops the values of the masked results it quotes", %{scope: scope} do
    execution = %{
      test: %{assertions: assertions(@header)},
      failure_reason: "1 failed: Header '#{@header}' has value '#{@observed}'; body #{@body}",
      assertion_results: [header_result("a-1")]
    }

    reason = TestDisplayMasking.failure_reason(execution, scope)

    refute reason =~ @observed
    refute reason =~ @card
    assert reason =~ "1 failed"
    assert TestDisplayMasking.failure_reason(execution, :unmasked) == execution.failure_reason
  end

  describe "a header or parameter that should not have been there" do
    # The result as `Assertions.Evaluator` stores it: what was found is in
    # the reason and nowhere else.
    setup do
      reason = "Header '#{@header}' should not be present but has value: #{@observed}"

      result =
        "a-1"
        |> header_result(%{"operator" => "absent", "reason" => reason})
        |> Map.drop(["expected", "actual"])

      %{result: result, reason: reason}
    end

    test "is masked in the result and in the execution's failure reason", ctx do
      execution = %{
        test: %{assertions: assertions(@header)},
        failure_reason: "1 failed: " <> ctx.reason,
        assertion_results: [ctx.result]
      }

      masked = "Header '#{@header}' should not be present but has value: #{@mask}"

      assert [%{"reason" => ^masked}] =
               TestDisplayMasking.assertion_results(execution, ctx.scope)

      assert TestDisplayMasking.failure_reason(execution, ctx.scope) == "1 failed: " <> masked
    end

    test "is shown when the tenant does not mask it", ctx do
      reason = String.replace(ctx.reason, @header, "Accept")
      result = %{ctx.result | "reason" => reason}

      execution = %{
        test: %{assertions: assertions("Accept")},
        failure_reason: reason,
        assertion_results: [result]
      }

      assert TestDisplayMasking.assertion_results(execution, ctx.scope) == [result]
      assert TestDisplayMasking.failure_reason(execution, ctx.scope) == reason
    end
  end

  # Over the real assertion modules, so a text one words anew fails here. The
  # value has a quote and the end of a text without one.
  test "no failed header or query assertion's text shows what was observed", %{scope: scope} do
    observed = "it's-SEKRIT is absent"
    request = %{headers: %{@header => observed}, query_params: %{"token" => observed}}
    response = %{status_code: 200, headers: %{@header => observed}}

    assertions =
      for {type, name_key, name} <- [
            {"request_header", "header_name", @header},
            {"request_query", "param_name", "token"},
            {"response_header", "header_name", @header}
          ],
          {operator, value} <- [
            {"equals", "want"},
            {"contains", "want"},
            {"matches_regex", "^want"},
            {"matches_regex", "SEKRIT("},
            {"not_exists", nil}
          ],
          not (type == "request_query" and operator == "matches_regex") do
        %{
          "id" => "#{type}-#{operator}-#{byte_size(value || "")}",
          "type" => type,
          name_key => name,
          "operator" => operator,
          "value" => value
        }
      end

    {_status, results} =
      Evaluator.evaluate(
        %{"combinator" => "and", "groups" => [], "assertions" => assertions},
        request,
        response,
        []
      )

    failed = AssertionHelpers.flatten_assertion_results(results)
    assert length(failed) == length(assertions)
    assert Enum.count(failed, &(&1.reason =~ observed)) >= 8

    execution = %{
      test: %{assertions: %{"assertions" => assertions}},
      failure_reason: Enum.map_join(failed, "; ", & &1.reason),
      assertion_results: results
    }

    shown = TestDisplayMasking.assertion_results(execution, scope)
    refute inspect(shown, limit: :infinity, printable_limit: :infinity) =~ "SEKRIT"
    refute TestDisplayMasking.failure_reason(execution, scope) =~ "SEKRIT"
  end

  test "no passed assertion's details show what was compared", %{scope: scope} do
    observed = "seen-SEKRIT"
    body = ~s({"card": "#{observed}", "note": "lunch"})

    request = %{
      headers: %{@header => observed},
      query_params: %{"token" => observed},
      url: "https://a.test/p?token=#{observed}&page=2",
      body: body
    }

    response = %{status_code: 200, headers: %{@header => observed}, response_text_body: body}

    assertions =
      for {type, fields} <- [
            {"request_header", %{"header_name" => @header}},
            {"request_query", %{"param_name" => "token"}},
            {"response_header", %{"header_name" => @header}},
            {"response_body", %{}},
            {"request_body", %{}},
            {"request_url", %{}}
          ],
          {operator, value} <- [{"equals", observed}, {"contains", observed}] do
        value =
          case {type, operator} do
            {"request_url", "equals"} -> request.url
            {"request_url", "contains"} -> "?token=#{observed}"
            {body_type, "equals"} when body_type in ["request_body", "response_body"] -> body
            {body_type, "contains"} when body_type in ["request_body", "response_body"] -> body
            _ -> value
          end

        Map.merge(fields, %{
          "id" => "#{type}-#{operator}",
          "type" => type,
          "operator" => operator,
          "value" => value
        })
      end

    json_paths =
      for type <- ["request_body", "response_body"] do
        %{
          "id" => "#{type}-path",
          "type" => type,
          "operator" => "json_path_equals",
          "path" => "$.card",
          "value" => observed
        }
      end

    assertions = assertions ++ json_paths

    {status, results} =
      Evaluator.evaluate(
        %{"combinator" => "and", "groups" => [], "assertions" => assertions},
        request,
        response,
        []
      )

    passed = AssertionHelpers.flatten_assertion_results(results)
    assert status == :success, inspect(Enum.reject(passed, & &1.passed))
    assert inspect(results, limit: :infinity) =~ "SEKRIT"

    execution = %{
      test: %{assertions: %{"assertions" => assertions}},
      # As they are read back from the database.
      assertion_results: results |> Jason.encode!() |> Jason.decode!()
    }

    for execution <- [execution, %{execution | assertion_results: results}] do
      shown = TestDisplayMasking.assertion_results(execution, scope)
      refute inspect(shown, limit: :infinity, printable_limit: :infinity) =~ "SEKRIT"
      # What is not secret stays.
      assert inspect(shown, limit: :infinity, printable_limit: :infinity) =~ "page=2"
    end
  end

  test "a failed check on a part of a body does not show the part", %{scope: scope} do
    body = ~s({"card": "#{@card}", "customer": {"card": "#{@card}"}})

    checks =
      for path <- ["$.card", "$.customer", "$..card", "$['card']"],
          do: {"json_path_equals", %{"path" => path, "value" => "want"}}

    checks = [{"is_empty", %{}}, {"contains", %{"value" => "want"}} | checks]

    assertions =
      for type <- ["request_body", "response_body"],
          {{operator, fields}, index} <- Enum.with_index(checks),
          not (type == "response_body" and operator == "is_empty") do
        Map.merge(fields, %{"id" => "#{type}-#{index}", "type" => type, "operator" => operator})
      end

    {:failure, results} =
      Evaluator.evaluate(
        %{"combinator" => "and", "groups" => [], "assertions" => assertions},
        %{headers: %{}, body: body},
        %{status_code: 200, headers: %{}, response_text_body: body},
        []
      )

    failed = AssertionHelpers.flatten_assertion_results(results)
    assert Enum.all?(failed, &(&1.passed == false))
    assert Enum.count(failed, &(inspect(&1) =~ @card)) > 7

    execution = %{
      test: %{assertions: %{"assertions" => assertions}},
      failure_reason: Enum.map_join(failed, "; ", &"#{&1.assertion_type}: #{&1.reason}"),
      assertion_results: results
    }

    shown = TestDisplayMasking.assertion_results(execution, scope)
    refute inspect(shown, limit: :infinity, printable_limit: :infinity) =~ @card

    reason = TestDisplayMasking.failure_reason(execution, scope)
    refute reason =~ @card
    assert reason =~ "request_body: Request body compared: value masked"
  end

  test "a body no pattern matches is shown, and so is what was looked for in it", ctx do
    for type <- ["request_body", "response_body"] do
      result = %{
        assertion_type: type,
        operator: "contains",
        passed: false,
        expected: "contains 'dinner'",
        actual: ~s({"note": "lunch"}),
        reason: "Body does not contain 'dinner'"
      }

      execution = %{test: nil, assertion_results: [result]}
      assert [^result] = TestDisplayMasking.assertion_results(execution, ctx.scope)
    end
  end

  test "a failed schema check still says where the body breaks the schema", ctx do
    for reason <- [
          "Validation failed: $.texts[0]: type must be string",
          "Schema validation failed: $.a: is required",
          "path is required for 'json_path_equals' operator"
        ] do
      result = %{assertion_type: "response_body", operator: "json_schema", reason: reason}
      execution = %{test: nil, assertion_results: [result]}
      assert [^result] = TestDisplayMasking.assertion_results(execution, ctx.scope)
    end
  end

  test "a path that filters on a value is hidden", ctx do
    result = %{
      assertion_type: "request_body",
      operator: "json_path_equals",
      reason: "JSONPath '$[?(@.card == \"#{@card}\")]' did not match any values"
    }

    execution = %{test: nil, assertion_results: [result]}
    assert [shown] = TestDisplayMasking.assertion_results(execution, ctx.scope)
    refute shown.reason =~ @card

    for {path, shown} <- [
          {"//order[card='#{@card}']/id", @mask},
          {"//id[contains(., '#{@card}')]", @mask},
          {"//order/card/text()", "//order/card/text()"},
          {"$.cards[0]", "$.cards[0]"}
        ] do
      conditions = %{"request_body_xml" => %{"xpath" => path, "actual" => "x"}}

      assert %{"request_body_xml" => %{"xpath" => ^shown}} =
               TestDisplayMasking.matched_conditions(conditions, ctx.scope)
    end
  end

  test "a long unbroken text in a failure reason is masked at once", ctx do
    token = String.duplicate("a", 200_000)
    execution = %{test: nil, assertion_results: [], failure_reason: "got " <> token}

    {time, reason} = :timer.tc(fn -> TestDisplayMasking.failure_reason(execution, ctx.scope) end)
    assert reason == "got " <> token
    # The quadratic form took minutes on this length.
    assert time < 5_000_000
  end

  test "a tenant without body patterns shows what a JSONPath found" do
    tenant = create_tenant(%{mask_body_patterns: []})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    result = %{
      "assertion_type" => "request_body",
      "reason" => "JSONPath '$.note' returned '\"lunch\"' but expected '\"dinner\"'"
    }

    assert [^result] =
             TestDisplayMasking.assertion_results(
               %{test: nil, assertion_results: [result]},
               tenant.id
             )
  end

  test "a result is judged by the header it was about, not the one the test has now", ctx do
    execution = %{
      test: %{assertions: assertions("X-Room")},
      assertion_results: [header_result("a-1")]
    }

    assert [%{"actual" => @mask, "reason" => reason}] =
             TestDisplayMasking.assertion_results(execution, ctx.scope)

    refute reason =~ @observed
  end

  describe "matched_conditions/2" do
    @conditions %{
      "evaluation_mode" => "interpreted",
      "response_delay_ms" => 20,
      "method" => %{"allowed" => ["GET"], "actual" => "GET"},
      "url" => %{
        "pattern" => "https://a.test/*",
        "actual" => "https://a.test/p?token=t-SEKRIT&q=1"
      },
      "path" => %{"pattern" => "/p?token=t-SEKRIT", "actual" => "/p?token=t-SEKRIT"},
      "header" => %{"name" => @header, "expected" => nil, "actual" => @observed},
      "query" => %{"name" => "token", "expected" => "t-SEKRIT", "actual" => "t-SEKRIT"},
      "request_body" => %{"operator" => "equals", "expected" => @body, "matched" => true},
      "request_body_json" => %{
        "json_path" => "$['card']",
        "expected" => nil,
        "actual" => [@card],
        "operator" => "json_path"
      },
      "request_body_xml" => %{"xpath" => "//order/card/text()", "actual" => [@card]}
    }

    test "hides what a condition compared and keeps the rest", %{scope: scope} do
      shown = TestDisplayMasking.matched_conditions(@conditions, scope)

      text = inspect(shown, limit: :infinity, printable_limit: :infinity)
      refute text =~ "SEKRIT"
      refute text =~ @card

      assert Map.take(shown, ["evaluation_mode", "response_delay_ms", "method"]) ==
               Map.take(@conditions, ["evaluation_mode", "response_delay_ms", "method"])

      assert shown["url"]["actual"] =~ "q=1"
      assert shown["header"] == %{"name" => @header, "expected" => nil, "actual" => @mask}
      assert shown["request_body"]["expected"] =~ "lunch"
    end

    test "hides a body fragment, and a piece of a masked query", %{scope: scope} do
      body = %{"request_body" => %{"operator" => "contains", "expected" => @card}}

      assert TestDisplayMasking.matched_conditions(body, scope)["request_body"]["expected"] ==
               @mask

      for {pattern, shown} <- [
            {"token=t-SEKRIT", "token=#{@mask}"},
            {"SEKRIT", @mask},
            {"t-SEKRIT&q=1", @mask},
            {"*token=t-SEKRIT*", @mask},
            {"token=t-SEK\\w+", @mask},
            {"*a.test/p*", "*a.test/p*"},
            {"/p", "/p"},
            {"q=1", "q=1"}
          ] do
        url = %{"pattern" => pattern, "actual" => "https://a.test/p?token=t-SEKRIT&q=1"}

        assert %{"url" => %{"pattern" => ^shown}} =
                 TestDisplayMasking.matched_conditions(%{"url" => url}, scope)
      end
    end

    test "hides what a wildcard name matched, and shows a header nobody masks", ctx do
      detail = fn name -> %{header: %{name: name, expected: nil, actual: "v"}} end

      assert TestDisplayMasking.matched_conditions(detail.("X-*"), ctx.scope).header.actual ==
               @mask

      assert TestDisplayMasking.matched_conditions(detail.("X-Room"), ctx.scope).header.actual ==
               "v"
    end

    test "returns what is stored under :unmasked" do
      assert TestDisplayMasking.matched_conditions(@conditions, :unmasked) == @conditions
    end
  end

  test "snapshot/2 masks a query string kept on its own", %{scope: scope} do
    for {query, shown} <- [
          {"token=tok-SEKRIT&page=2", "token=#{@mask}&page=2"},
          {"page=2", "page=2"},
          {"", ""},
          {nil, nil}
        ] do
      assert TestDisplayMasking.snapshot(%{"query_string" => query}, scope) ==
               %{"query_string" => shown}

      assert TestDisplayMasking.snapshot(%{query_string: query}, scope) ==
               %{query_string: shown}
    end
  end

  test "snapshot/2 masks headers, the body and the query string", %{scope: scope} do
    snapshot = %{
      "method" => "GET",
      "path" => "/pay?token=tok-SEKRIT&page=2",
      "headers" => %{@header => @observed, "accept" => "*/*"},
      "body_preview" => @body
    }

    assert TestDisplayMasking.snapshot(snapshot, scope) == %{
             "method" => "GET",
             "path" => "/pay?token=#{@mask}&page=2",
             "headers" => %{@header => @mask, "accept" => "*/*"},
             "body_preview" => DataMasker.mask_body(@body, scope)
           }

    assert TestDisplayMasking.snapshot(snapshot, :unmasked) == snapshot
  end

  describe "the update review" do
    test "headers_diff/2 masks both sides of a masked header's change", %{scope: scope} do
      diff = %{
        @header => %{"change" => "changed", "old" => "cust-old", "new" => "cust-new"},
        "etag" => %{"change" => "added", "new" => "abc"}
      }

      assert TestDisplayMasking.headers_diff(diff, scope) == %{
               @header => %{"change" => "changed", "old" => @mask, "new" => @mask},
               "etag" => %{"change" => "added", "new" => "abc"}
             }

      assert TestDisplayMasking.headers_diff(diff, :unmasked) == diff
    end

    test "body_diff/2 masks the lines of a body diff", %{scope: scope} do
      diff = ~s(- "card": "#{@card}",\n+ "card": "9999-0000",\n  "note": "lunch")

      masked = TestDisplayMasking.body_diff(diff, scope)

      refute masked =~ @card
      refute masked =~ "9999-0000"
      assert masked =~ ~s("note": "lunch")
      assert TestDisplayMasking.body_diff(nil, scope) == nil
    end
  end

  describe "observed_actual/3" do
    test "reads the value from the execution, not from what was posted" do
      execution = %{assertion_results: %{"assertions" => [header_result("a-1")]}}

      assert TestDisplayMasking.observed_actual(execution, "a-1", @mask) == @observed
    end

    test "gives a decoded body as its encoding" do
      execution = %{
        assertion_results: [
          %{"assertion_id" => "a-1", "assertion_type" => "response_body", "actual" => %{"a" => 1}}
        ]
      }

      assert TestDisplayMasking.observed_actual(execution, "a-1", "posted") == ~s({"a":1})
    end

    test "falls back to what was posted for a result that holds no value" do
      execution = %{assertion_results: [%{"assertion_id" => "a-1", "actual" => nil}]}

      assert TestDisplayMasking.observed_actual(execution, "a-1", "posted") == "posted"
      assert TestDisplayMasking.observed_actual(execution, "other", "posted") == "posted"
    end
  end

  test "exchange_data/2 masks the linked exchange the editor keeps", %{scope: scope} do
    data = %{
      request_headers: %{@header => @observed},
      response_headers: %{"content-type" => "application/json"},
      query_params: %{"token" => "tok-SEKRIT"},
      request_body: "",
      response_body: @body,
      request_header_names: [@header]
    }

    masked = TestDisplayMasking.exchange_data(data, scope)

    assert masked.request_headers == %{@header => @mask}
    assert masked.query_params == %{"token" => @mask}
    refute masked.response_body =~ @card
    assert masked.request_header_names == [@header]
    assert TestDisplayMasking.exchange_data(data, :unmasked) == data
  end

  describe "the monitor's test execution panel" do
    setup ctx do
      spy =
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "Panel spy",
          type: :spy,
          status_code: 200,
          assertions: assertions(@header)
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      execution =
        TestExecution
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            test_id: spy.id,
            execution_type: :spy,
            execution_result: :failure,
            match_type: :conditions,
            assertion_results: %{
              "passed_count" => 0,
              "failed_count" => 1,
              "assertions" => [header_result("a-1")]
            }
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      %{spy: spy, execution: execution}
    end

    @exchange_id "01a0e2bf-0000-7000-8000-000000000001"

    defp panel(ctx, peek) do
      render_component(&HttpExchangeComponents.test_execution_details/1,
        test_executed: true,
        test_id: ctx.spy.id,
        test_execution_id: ctx.execution.id,
        exchange_id: @exchange_id,
        tenant_id: ctx.tenant.id,
        peek: peek
      )
    end

    test "masks the results like the exchange they belong to", ctx do
      html = panel(ctx, nil)

      assert html =~ "request_header"
      assert html =~ @mask
      refute html =~ @observed
      refute html =~ @expected
      refute html =~ "data-peek"
    end

    test "offers a viewer who may look at masked values a peek per result", ctx do
      ref = MaskedValue.peek_ref("http", @exchange_id, @exchange_id, "assertion", 0)

      html = panel(ctx, %{target: nil, values: %{}})
      assert html =~ ~s(phx-value-row="#{ref}")
      refute html =~ @observed
      refute html =~ @expected

      # The stored result is drawn once the page holds it for the ref.
      html = panel(ctx, %{target: nil, values: %{ref => header_result("a-1")}})
      assert html =~ @observed
      assert html =~ @expected
    end
  end
end
