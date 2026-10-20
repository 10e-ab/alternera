defmodule ReactiveProxy.Proxy.Streaming.LocalAnswerTest do
  @moduledoc """
  `Streaming.LocalAnswer`: what every codec sends for a pipeline's stop,
  and what the recorder writes for it.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.ExchangeMetadata
  alias ReactiveProxy.Proxy.Streaming.LocalAnswer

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

    test "an unanswered body_too_large fails closed with its own status" do
      stop = %{status: :error, error: %{type: "body_too_large", status: 413}}
      assert {:fail_closed, answer} = LocalAnswer.for_stop(stop)
      assert answer.status == 413
      assert answer.body == ~s({"error":"pipeline_failed"})

      stop = %{status: :error, error: %{type: "body_too_large", status: 502}}
      assert {:fail_closed, %{status: 502}} = LocalAnswer.for_stop(stop)
    end

    test "an unanswered body_unavailable fails closed 502 on either side" do
      stop = %{status: :error, error: %{type: "body_unavailable", status: 502}}
      assert {:fail_closed, %{status: 502}} = LocalAnswer.for_stop(stop)
    end

    test "another error's status does not reach the wire" do
      stop = %{status: :error, error: %{type: "failed", status: 418}}
      assert {:fail_closed, %{status: 502}} = LocalAnswer.for_stop(stop)
    end

    test "an unanswered failure fails closed with a body that names nothing internal" do
      stop = %{status: :error, error: %{type: "timeout", step_id: "script-1"}}
      assert {:fail_closed, answer} = LocalAnswer.for_stop(stop)
      assert answer.status == 502
      assert answer.body == ~s({"error":"pipeline_failed"})
      assert answer.headers == [{"Content-Type", "application/json"}]
      refute answer.body =~ "script-1"
    end

    test "a failure the client reads as XML fails closed in XML" do
      for type <- ["application/xml", "text/xml"] do
        stop = %{status: :error, error: %{type: "script_error"}, fail_closed_type: type}
        assert {:fail_closed, answer} = LocalAnswer.for_stop(stop)
        assert answer.status == 502

        assert answer.body ==
                 ~s(<?xml version="1.0" encoding="UTF-8"?><error>pipeline_failed</error>)

        assert answer.headers == [{"Content-Type", type}]
        assert answer.content_type == type
      end
    end

    test "a fail-closed answer is never labelled with a vendor type" do
      assert %{content_type: "application/xml", body: "<?xml" <> _} =
               LocalAnswer.fail_closed("application/soap+xml")

      assert %{content_type: "application/json"} =
               LocalAnswer.fail_closed("application/vnd.x+json")

      assert %{content_type: "application/json"} = LocalAnswer.fail_closed(nil)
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
end
