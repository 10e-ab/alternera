defmodule AlterneraProxy.Proxy.Streaming.LocalAnswerTest do
  @moduledoc """
  `Streaming.LocalAnswer`: what every codec sends for a pipeline's stop,
  and what the recorder writes for it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.ExchangeMetadata
  alias AlterneraProxy.Proxy.Streaming.LocalAnswer

  describe "for_stop/1" do
    test "an answer goes out with its content type as a header" do
      stop = %{
        status: :respond,
        answer: %{status: 201, headers: [{"x-a", "1"}], body: "ok", content_type: "text/plain"}
      }

      assert {:respond, answer} = LocalAnswer.for_stop(stop)
      assert answer.status == 201
      assert answer.headers == [{"x-a", "1"}, {"Content-Type", "text/plain"}]
      assert answer.body == "ok"
    end

    test "a content-type header the answer names wins over its content type" do
      answer =
        LocalAnswer.with_content_type(%{
          status: 200,
          headers: [{"Content-Type", "application/xml"}],
          body: nil,
          content_type: "text/plain"
        })

      assert answer.headers == [{"Content-Type", "application/xml"}]
      assert answer.body == ""
    end

    test "an unanswered failure sends the answer the stop carries" do
      # Built where the stop was made (`Runner.fail_closed_answer/3`); the
      # status and body rules are `Pipelines.ErrorAnswer`'s.
      answer = %{
        status: 404,
        headers: [{"Content-Type", "application/json"}, {"Content-Language", "en"}],
        body: ~s({"error":{"code":"http_status"}}),
        content_type: "application/json"
      }

      stop = %{
        status: :error,
        error: %{type: "http_status", status: 404},
        fail_closed_type: "application/json",
        fail_closed_answer: answer
      }

      assert LocalAnswer.for_stop(stop) == {:fail_closed, answer}
    end

    test "an error stop without its answer is a missed place, not a silent default" do
      stop = %{status: :error, error: %{type: "timeout"}, step_id: "script-1"}

      assert_raise ArgumentError, ~r/without its fail_closed_answer/, fn ->
        LocalAnswer.for_stop(stop)
      end
    end

    test "a fail-closed answer is never labelled with a vendor type" do
      assert LocalAnswer.fail_closed_type(nil, "application/soap+xml") == "application/xml"
      assert LocalAnswer.fail_closed_type(nil, "application/vnd.x+json") == "application/json"
      assert LocalAnswer.fail_closed_type(nil, nil) == "application/json"
    end

    test "no stop, nothing to send" do
      assert LocalAnswer.for_stop(nil) == nil
      assert LocalAnswer.for_stop(%{status: :cont}) == nil
    end
  end

  describe "fail_closed_type/2" do
    test "the message's kind when the client takes it" do
      # A browser's Accept ends in */*: it gets what the API speaks, and
      # application/xhtml+xml (a page, not XML data) does not count.
      browser =
        "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,*/*;q=0.8"

      assert LocalAnswer.fail_closed_type(browser, "application/json") == "application/json"
      assert LocalAnswer.fail_closed_type(browser, "application/xml") == "application/xml"
      assert LocalAnswer.fail_closed_type("*/*", "text/xml; charset=utf-8") == "text/xml"

      assert LocalAnswer.fail_closed_type("application/*", "application/json") ==
               "application/json"

      # A range of the same kind takes it too.
      assert LocalAnswer.fail_closed_type("application/vnd.api+json", "application/json") ==
               "application/json"

      # An Accept that names neither JSON nor XML leaves it to the message.
      assert LocalAnswer.fail_closed_type("text/html", "application/xml") == "application/xml"

      assert LocalAnswer.fail_closed_type("application/json;q=0", "application/xml") ==
               "application/xml"
    end

    test "else the first JSON or XML type the client asks for, by preference" do
      assert LocalAnswer.fail_closed_type("application/xml", "application/json") ==
               "application/xml"

      assert LocalAnswer.fail_closed_type("application/json", "text/xml") == "application/json"

      assert LocalAnswer.fail_closed_type("text/html, text/xml;q=0.9, */*;q=0.1", nil) ==
               "text/xml"

      assert LocalAnswer.fail_closed_type("application/xml;q=0.5, application/json", "text/csv") ==
               "application/json"

      # xhtml alone is not a request for XML.
      assert LocalAnswer.fail_closed_type("application/xhtml+xml", nil) == "application/json"
    end

    test "the message's kind, a vendor type as its base, else JSON" do
      assert LocalAnswer.fail_closed_type(nil, "application/soap+xml") == "application/xml"
      assert LocalAnswer.fail_closed_type(nil, "application/vnd.api+json") == "application/json"
      assert LocalAnswer.fail_closed_type(nil, "text/csv") == "application/json"
      assert LocalAnswer.fail_closed_type(nil, nil) == "application/json"
    end
  end

  describe "request_stop/1" do
    test "the cascade's answer or failure" do
      stop = %{status: :respond, answer: %{status: 200}}
      assert LocalAnswer.request_stop(%ExchangeMetadata{result: stop}) == stop
      assert LocalAnswer.request_stop(%ExchangeMetadata{result: %{status: :cont}}) == nil
      assert LocalAnswer.request_stop(%ExchangeMetadata{}) == nil
    end
  end

  describe "put_recording/2" do
    test "an answer marks the exchange answered by a pipeline" do
      stop = %{status: :respond, answer: %{status: 200}, handled_by: nil, step_id: "r"}
      assert %{answered_by: "pipeline"} = LocalAnswer.put_recording(%ExchangeMetadata{}, stop)
    end

    test "a failure does not" do
      stop = %{status: :error, error: nil, handled_by: nil}
      assert LocalAnswer.put_recording(%ExchangeMetadata{}, stop).answered_by == nil
    end

    test "a nil stop passes the metadata through" do
      meta = %ExchangeMetadata{pipelines_applied: true}
      assert LocalAnswer.put_recording(meta, nil) == meta
    end
  end

  describe "replaceable_by_mock?/1 and replace_with_mock/3 (spec 067 FR-058, FR-059)" do
    @respond %{
      status: :respond,
      pipeline_id: "p1",
      step_id: "respond",
      answer: %{status: 503, headers: [], body: "maintenance"}
    }

    test "a pipeline's own answer may be replaced, an On error's on the request too" do
      assert LocalAnswer.replaceable_by_mock?(@respond)
      assert LocalAnswer.replaceable_by_mock?(Map.put(@respond, :handled_by, "p0"))
    end

    test "a failure, a cache hit and an answer to an upstream failure never are" do
      fail_closed = %{status: :error, error: %{type: "auth_failed"}, fail_closed_answer: %{}}
      refute LocalAnswer.replaceable_by_mock?(fail_closed)
      refute LocalAnswer.replaceable_by_mock?(%{fail_closed | error: %{type: "blocked"}})
      refute LocalAnswer.replaceable_by_mock?(Map.put(@respond, :answered_by, "cache"))
      refute LocalAnswer.replaceable_by_mock?(Map.put(@respond, :upstream_failure, true))
      refute LocalAnswer.replaceable_by_mock?(nil)
    end

    test "the mock's answer goes out, recorded as the mock's in place of the pipeline's" do
      answer = %{status: 200, headers: [{"content-type", "application/json"}], body: "{}"}
      stop = LocalAnswer.replace_with_mock(Map.put(@respond, :handled_by, "p0"), answer, "t1")

      assert {:respond, %{status: 200, body: "{}"}} = LocalAnswer.for_stop(stop)
      assert stop.replaced_answer_of == %{pipeline_id: "p0", step_id: "respond"}

      meta =
        LocalAnswer.put_recording(
          %ExchangeMetadata{pipelines: [%{execution_data: %{summary: %{}}}]},
          stop
        )

      assert meta.answered_by == "mock"
      assert [%{execution_data: %{summary: summary}}] = meta.pipelines
      assert summary.answered_by == %{test_id: "t1"}
      assert summary.replaced_answer_of == %{pipeline_id: "p0", step_id: "respond"}
    end
  end
end
