defmodule ReactiveProxy.Proxy.Streaming.LocalAnswerTest do
  @moduledoc """
  `Streaming.LocalAnswer`: what every codec sends for a pipeline's stop,
  and what the recorder writes for it.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.LocalAnswer

  describe "for_stop/1" do
    test "an answer goes out with its content type as a header" do
      stop = %{
        status: :respond,
        answer: %{status: 201, headers: [{"x-a", "1"}], body: "ok", content_type: "text/plain"}
      }

      assert {:respond, answer} = LocalAnswer.for_stop(stop)
      assert answer.status == 201
      assert answer.headers == [{"x-a", "1"}, {"content-type", "text/plain"}]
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

    test "an unanswered failure fails closed with a body that names nothing internal" do
      stop = %{status: :error, error: %{type: "timeout", step_id: "script-1"}}
      assert {:fail_closed, answer} = LocalAnswer.for_stop(stop)
      assert answer.status == 502
      assert answer.body == ~s({"error":"pipeline_failed"})
      assert answer.headers == [{"content-type", "application/json"}]
      refute answer.body =~ "script-1"
    end

    test "no stop, nothing to send" do
      assert LocalAnswer.for_stop(nil) == nil
      assert LocalAnswer.for_stop(%{status: :cont}) == nil
    end
  end

  describe "request_stop/1" do
    test "the cascade's answer or failure" do
      stop = %{status: :respond, answer: %{status: 200}}
      assert LocalAnswer.request_stop(%{result: stop}) == stop
      assert LocalAnswer.request_stop(%{result: %{status: :cont}}) == nil
      assert LocalAnswer.request_stop(%{result: nil}) == nil
      assert LocalAnswer.request_stop(nil) == nil
    end
  end

  describe "put_recording/2" do
    test "an answer marks the exchange answered by a pipeline" do
      meta = %{applied_pipelines: [], matching_pipelines: []}
      stop = %{status: :respond, answer: %{status: 200}, handled_by: nil, step_id: "r"}
      assert %{answered_by: "pipeline"} = LocalAnswer.put_recording(meta, stop)
    end

    test "a failure does not" do
      meta = %{applied_pipelines: [], matching_pipelines: []}
      stop = %{status: :error, error: nil, handled_by: nil}
      refute Map.has_key?(LocalAnswer.put_recording(meta, stop), :answered_by)
    end

    test "nil meta and nil stop pass through" do
      assert LocalAnswer.put_recording(nil, %{status: :respond}) == nil
      assert LocalAnswer.put_recording(%{a: 1}, nil) == %{a: 1}
    end
  end
end
