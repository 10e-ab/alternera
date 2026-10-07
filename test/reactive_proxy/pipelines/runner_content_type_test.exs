defmodule ReactiveProxy.Pipelines.RunnerContentTypeTest do
  @moduledoc """
  A body step that sets the content type (`{:ok, body, summary,
  %{content_type: value}}`, `ReactiveProxy.Plugin`): `Runner.run_body/4`
  hands it to the later steps' contexts and returns the last one set; a
  value `Plugin.check_content_type/1` refuses fails the step and leaves
  body and content type as they stood; nil changes nothing.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Plugin

  defp script(source),
    do: %{
      "plugin" => "script",
      "settings" => %{"direction" => "request", "language" => "lua", "source" => source}
    }

  defp run(sources, body \\ "x", content_type \\ "text/plain") do
    pipeline = %{
      id: "p",
      name: "types",
      tenant_id: nil,
      steps: Runner.prepare(Enum.map(sources, &script/1))
    }

    Runner.run_body([pipeline], :request_body, body, content_type)
  end

  test "a step's content type comes back, and the next step's context has it" do
    assert {"text/csv|text/csv", [[%{outcome: :applied}, %{outcome: :applied}]], "text/csv"} =
             run([
               ~s|return req.body, "text/csv"|,
               ~s{return req.content_type .. "|" .. req.content_type}
             ])
  end

  test "the last step to set one wins" do
    assert {"x", _outcomes, "application/xml"} =
             run([~s|return req.body, "text/csv"|, ~s|return req.body, "application/xml"|])
  end

  test "no second value, or nil, keeps the content type" do
    assert {"y", _outcomes, "text/plain"} = run(["return 'y'", "return req.body, nil"])
    assert {"x", [[%{outcome: :skipped}]], nil} = run(["return nil"], "x", nil)
  end

  test "a value that is not one header value fails the step; later steps still run" do
    for {value, reason} <- [
          {~s|"text/plain\\r\\nX-Injected: 1"|, "control character"},
          {~s|"a\\0b"|, "control character"},
          {~s|"a\\tb"|, "control character"},
          {~s|""|, "empty"},
          {~s|string.rep("a", 257)|, "over 256"},
          {~s|" text/plain"|, "space"}
        ] do
      log =
        capture_log(fn ->
          assert {"x!", [[%{outcome: :failed, error: error}, %{outcome: :applied}]], "text/plain"} =
                   run(["return 'changed', #{value}", "return req.body .. '!'"])

          assert error =~ "invalid content type: "
          assert error =~ reason
        end)

      refute log =~ "X-Injected"
    end
  end

  test "check_content_type/1" do
    assert :ok = Plugin.check_content_type("application/json; charset=utf-8")
    assert :ok = Plugin.check_content_type(String.duplicate("a", 256))
    assert {:error, _} = Plugin.check_content_type(String.duplicate("a", 257))
    assert {:error, _} = Plugin.check_content_type("a\nb")
    assert {:error, _} = Plugin.check_content_type("a\x7Fb")
    assert {:error, _} = Plugin.check_content_type("")
    assert {:error, _} = Plugin.check_content_type(:json)
  end
end
