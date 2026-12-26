defmodule Alternera.Testing.ExecutionScopeRedactionTest do
  @moduledoc """
  What an exchange's redaction scope removes from a test execution, over the
  real assertion and condition modules, so a text they write is covered as
  they write it.
  """
  use ExUnit.Case, async: true

  alias Alternera.DataRedactor.Scope
  alias Alternera.Matching

  alias Alternera.Testing.Assertions.{
    Evaluator,
    RequestHeaderAssertion,
    RequestQueryAssertion,
    ResponseHeaderAssertion
  }

  alias Alternera.Testing.ExecutionScopeRedaction
  alias Alternera.Testing.Review
  alias Alternera.Testing.TestExecutionRecorder

  @redacted Alternera.DataRedactor.redacted_value()
  @body ~s({"token":"body-secret","room":"1"})
  @redacted_body ~s({"token": "#{@redacted}","room":"1"})

  @scope %Scope{
    tenant_id: nil,
    headers: ["X-Api-Key", "set-cookie"],
    query_params: ["Token"],
    request_body: [~s("token":"[^"]+")],
    response_body: [~s("token":"[^"]+")]
  }

  @request %{
    method: "POST",
    host: "a.test",
    path: "/p",
    scheme: "https",
    port: 443,
    url: "https://a.test/p?token=query-secret&room=1",
    query_string: "token=query-secret&room=1",
    query_params: %{"token" => "query-secret", "room" => "1"},
    headers: %{
      "x-api-key" => "header-secret",
      "x-room" => "1",
      "referer" => "https://b.test/?token=referer-secret"
    },
    body: @body
  }

  defp evaluate(assertions, response_body \\ @body) do
    assertions =
      for {assertion, id} <- Enum.with_index(assertions), do: Map.put(assertion, "id", "#{id}")

    {_status, results} =
      Evaluator.evaluate(
        %{"combinator" => "and", "assertions" => [], "groups" => [%{"assertions" => assertions}]},
        @request,
        %{
          status_code: 200,
          headers: %{"set-cookie" => "header-secret", "x-room" => "1"},
          response_text_body: response_body
        },
        []
      )

    results
  end

  defp snapshot(changes \\ %{}) do
    Map.merge(
      %{
        method: "POST",
        path: "/p",
        host: "a.test",
        query_string: @request.query_string,
        headers: %{"accept" => "*/*"},
        body: @body,
        body_truncated: false,
        body_redacted: false
      },
      changes
    )
  end

  defp redact(attrs, scope \\ @scope),
    do: ExecutionScopeRedaction.execution(attrs, scope)

  defp redacted_results(results, snapshot \\ snapshot()) do
    redacted =
      redact(%{execution_type: :spy, request_snapshot: snapshot, assertion_results: results})

    [%{assertions: leaves}] = redacted.assertion_results.groups
    leaves
  end

  defp dump(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  describe "the request snapshot" do
    test "loses the listed query parameters and what the patterns match" do
      %{request_snapshot: snapshot} = redact(%{request_snapshot: snapshot()})

      assert snapshot.query_string == "token=#{@redacted}&room=1"
      assert snapshot.body == @redacted_body
      assert snapshot.host == "a.test"
    end

    test "loses a cut body whole, since the cut may split a secret" do
      cut = snapshot(%{body: ~s({"token":"body-sec), body_truncated: true})
      assert redact(%{request_snapshot: cut}).request_snapshot.body == @redacted

      no_patterns = %{@scope | request_body: []}
      assert redact(%{request_snapshot: cut}, no_patterns).request_snapshot.body == cut.body
    end

    test "is left alone without a query or under an empty scope" do
      assert redact(%{request_snapshot: snapshot(%{query_string: nil})}).request_snapshot.query_string ==
               nil

      attrs = %{request_snapshot: snapshot(), assertion_results: evaluate([])}
      assert redact(attrs, %Scope{tenant_id: nil}) == attrs
    end
  end

  describe "assertion results" do
    test "on a listed header or parameter hold no value, whatever the operator" do
      for {module, type, key, name, value} <- [
            {RequestQueryAssertion, "request_query", "param_name", "token", "query-secret"},
            {RequestHeaderAssertion, "request_header", "header_name", "X-API-Key",
             "header-secret"},
            {RequestHeaderAssertion, "request_header", "header_name", "Referer",
             "referer-secret"},
            {ResponseHeaderAssertion, "response_header", "header_name", "Set-Cookie",
             "header-secret"}
          ],
          operator <- module.supported_operators(),
          expected <- [value, "other"] do
        results =
          evaluate([%{"type" => type, key => name, "operator" => operator, "value" => expected}])

        [%{assertions: [before]}] = results.groups
        [leaf] = redacted_results(results)

        refute dump(leaf) =~ "-secret", "#{type} #{operator} #{expected}: #{dump(leaf)}"
        assert leaf.passed == before.passed
        assert leaf.assertion_id == "0"
      end
    end

    test "still say that a listed name was missing" do
      [leaf] =
        [%{"type" => "request_header", "header_name" => "Set-Cookie", "operator" => "exists"}]
        |> evaluate()
        |> redacted_results()

      assert leaf.reason == "Header 'Set-Cookie' is not present"
    end

    # An invalid pattern's text names no header, so it may be a listed one's.
    test "on an invalid pattern do not keep it" do
      results =
        evaluate(
          for type <- ["request_header", "response_header"], operator <- ["matches_regex"] do
            %{
              "type" => type,
              "header_name" => "x-api-key",
              "operator" => operator,
              "value" => "tok-secret("
            }
          end
        )

      assert dump(results) =~ "Invalid regex pattern"
      refute dump(redacted_results(results)) =~ "tok-secret"
    end

    test "on any other header or parameter are kept" do
      results =
        evaluate([
          %{
            "type" => "request_query",
            "param_name" => "room",
            "operator" => "equals",
            "value" => "2"
          },
          %{
            "type" => "response_header",
            "header_name" => "x-room",
            "operator" => "equals",
            "value" => "1"
          },
          %{"type" => "status_code", "operator" => "equals", "value" => "500"}
        ])

      [%{assertions: before}] = results.groups
      assert redacted_results(results) == before
    end

    test "on a body with a secret hold none, whatever the operator" do
      for type <- ["request_body", "response_body"],
          {operator, value} <- [
            {"equals", @body},
            {"equals", "{}"},
            {"contains", "body-secret"},
            {"contains", "nothing"},
            {"not_contains", "body-secret"},
            {"matches", "body-secret"},
            {"matches", "^nothing$"},
            {"json_path_equals", "body-secret"},
            {"json_path_equals", "nothing"},
            {"is_empty", nil},
            {"not_empty", nil}
          ] do
        assertion = %{
          "type" => type,
          "operator" => operator,
          "value" => value,
          "path" => "$.token"
        }

        [leaf] = [assertion] |> evaluate() |> redacted_results()
        refute dump(leaf) =~ "body-secret", "#{type} #{operator} #{value}: #{dump(leaf)}"
      end
    end

    test "on a body the patterns find nothing in are kept" do
      clean = ~s({"room":"1"})

      assertions = [
        %{"type" => "response_body", "operator" => "equals", "value" => "{}"},
        %{
          "type" => "response_body",
          "operator" => "json_path_equals",
          "path" => "$.room",
          "value" => "2"
        }
      ]

      results = evaluate(assertions, clean)
      [%{assertions: before}] = results.groups
      assert redacted_results(results) == before
    end

    test "keep a differing body as the patterns leave it" do
      [leaf] =
        [%{"type" => "response_body", "operator" => "equals", "value" => "{}"}]
        |> evaluate()
        |> redacted_results()

      assert leaf.actual == @redacted_body
      assert leaf.expected == "{}"
      assert leaf.reason == "Response body does not match expected value"
    end

    test "on the URL lose the listed parameters" do
      for value <- [@request.url, "https://other.test/?a=1"] do
        [leaf] =
          [%{"type" => "request_url", "operator" => "equals", "value" => value}]
          |> evaluate()
          |> redacted_results()

        refute dump(leaf) =~ "query-secret"
      end
    end

    test "of a mock, with string keys, are redacted too" do
      results = %{
        "type" => "group",
        "assertions" => [
          %{
            "assertion_type" => "request_query",
            "passed" => true,
            "message" => "Query parameter 'token' equals 'query-secret'"
          }
        ],
        "groups" => []
      }

      attrs = %{
        execution_type: :mock,
        request_snapshot: snapshot(),
        assertion_results: results,
        response_snapshot: %{body: @body}
      }

      redacted = redact(attrs)

      assert [%{"passed" => true, "message" => message}] =
               redacted.assertion_results["assertions"]

      assert message == "Query parameter 'token': value redacted"
      # The test's own stored answer.
      assert redacted.response_snapshot == attrs.response_snapshot
    end
  end

  test "a crashed evaluation's message, which can quote a value, is withheld" do
    results = %{assertions: [%{passed: false, reason: "crashed: header-secret"}]}
    attrs = %{execution_type: :spy, request_snapshot: snapshot(), assertion_results: results}

    assert redact(attrs).assertion_results ==
             %{assertions: [%{passed: false, reason: @redacted}]}
  end

  test "a failing assertion whose value was redacted cannot be accepted" do
    results = %{
      "assertions" => [
        %{"assertion_id" => "a", "passed" => false, "actual" => @redacted_body},
        %{"assertion_id" => "b", "passed" => false, "actual" => %{"token" => @redacted}},
        %{"assertion_id" => "c", "passed" => false, "actual" => "seen"}
      ]
    }

    execution = %{assertion_results: results}
    assert Review.Assertions.acceptable(execution) == [{"c", {:value, "seen"}}]
    assert Review.Assertions.redacted_failures(execution) == ["a", "b"]
  end

  test "matched conditions lose the values they matched" do
    for condition <- [
          %{
            "type" => "url",
            "operator" => "equals",
            "pattern" => @request.url
          },
          %{
            "type" => "path",
            "operator" => "equals_with_query",
            "pattern" => "/p?token=query-secret&room=1"
          },
          %{
            "type" => "query",
            "field" => "token",
            "operator" => "equals",
            "value" => "query-secret"
          },
          %{
            "type" => "header",
            "name" => "x-api-key",
            "operator" => "equals",
            "value" => "header-secret"
          },
          %{
            "type" => "header",
            "name" => "x-api-*",
            "operator" => "equals",
            "value" => "header-secret"
          },
          %{"type" => "request_body", "operator" => "contains", "value" => "body-secret"},
          %{
            "type" => "request_body_json",
            "json_path" => "$.token",
            "operator" => "json_path",
            "expected_value" => "body-secret"
          }
        ] do
      assert {{:match, details}, _} =
               {Matching.evaluate_with_details([condition], @request, %{}), condition}

      assert dump(details) =~ "-secret"

      attrs = %{
        request_snapshot: snapshot(),
        matched_conditions: Map.put(details, :evaluation_mode, :interpreted)
      }

      redacted = redact(attrs).matched_conditions
      refute dump(redacted) =~ "-secret"
      assert redacted.evaluation_mode == :interpreted
      assert Map.keys(redacted) == Map.keys(attrs.matched_conditions)
    end
  end

  test "a received response's snapshot loses its headers and body" do
    attrs = %{
      execution_type: :spy,
      response_snapshot: %{
        headers: %{"set-cookie" => "header-secret"},
        body: @body,
        body_truncated: false
      }
    }

    refute dump(redact(attrs)) =~ "-secret"
  end

  test "the row and the live broadcast are redacted alike, and store no scope" do
    attrs = %{
      tenant_id: Ecto.UUID.generate(),
      execution_type: :spy,
      request_snapshot: snapshot(),
      redaction: @scope
    }

    {id, row} = TestExecutionRecorder.build_db_record(attrs)
    broadcast = TestExecutionRecorder.build_execution_map(attrs, id)

    assert row.request_snapshot == broadcast.request_snapshot
    refute dump([row, broadcast]) =~ "-secret"
    refute Map.has_key?(row, :redaction)
    refute Map.has_key?(broadcast, :redaction)
  end
end
