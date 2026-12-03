defmodule AlterneraProxy.Pipelines.RunnerContentTypeTest do
  @moduledoc """
  A body step that sets the content type (`{:ok, body, summary,
  %{content_type: value}}`, `AlterneraProxy.Plugin`): `Runner.run_body/5`
  hands it to the later steps' contexts and returns the last one set; a
  value `Plugin.check_content_type/1` refuses fails the step and leaves
  body and content type as they stood; nil changes nothing. The steps are
  the pre-sections flat list (`Runner.prepare/2` gives them `continue`),
  so a failed step does not stop the later ones.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Plugin

  defp script(source),
    do: %{
      "plugin" => "script",
      "settings" => %{"direction" => "request", "language" => "lua", "source" => source}
    }

  defp run(sources, body \\ "x", content_type \\ "text/plain") do
    pipeline =
      Map.merge(
        %{id: "p", name: "types", tenant_id: nil},
        Runner.prepare(Enum.map(sources, &script/1))
      )

    %Result{body: body, outcomes: outcomes, content_type: content_type} =
      Runner.run_body([pipeline], :request_body, body, content_type)

    {body, outcomes, content_type}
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

  # F22 of the 2026-11-28 review: a Content-Type header write in a body
  # phase becomes the body's type (`Plugin.CallAdapter`), so a later step
  # read the client's header instead of it.
  test "a later step reads the Content-Type an earlier step wrote; the message keeps its own" do
    # Each step reads the body, so both run in the body phase.
    reads_body = %{
      "to" => %{"in" => "vars", "name" => "a"},
      "from" => %{"in" => "request_body", "path" => "a"}
    }

    set = fn values ->
      %{"plugin" => "set", "settings" => %{"values" => [reads_body | values]}}
    end

    pipeline =
      Map.merge(
        %{id: "p", name: "types", tenant_id: nil},
        Runner.prepare([
          set.([
            %{
              "value" => "application/x-test",
              "to" => %{"in" => "request_headers", "name" => "Content-Type"}
            }
          ]),
          set.([
            %{
              "to" => %{"in" => "vars", "name" => "ct"},
              "from" => %{"in" => "request_headers", "name" => "content-type"}
            }
          ])
        ])
      )

    exchange =
      Runner.exchange(%{
        method: "POST",
        path: "/",
        headers: %{"Content-Type" => "application/json", "x-other" => "1"}
      })

    result =
      Runner.run_body([pipeline], :request_body, ~s({"a":1}), "application/json", exchange)

    assert result.content_type == "application/x-test"
    assert result.exchange.vars["ct"] == "application/x-test"
    # The head goes out with the body's type: the message keeps the
    # client's header, spelled as it came, and no second one.
    assert result.exchange.request.headers == %{
             "Content-Type" => "application/json",
             "x-other" => "1"
           }
  end

  test "on the response, a message that had no Content-Type is left with none" do
    reads_body = %{
      "to" => %{"in" => "vars", "name" => "a"},
      "from" => %{"in" => "response_body", "path" => "a"}
    }

    set = fn values ->
      %{
        "plugin" => "set",
        "settings" => %{"direction" => "response", "values" => [reads_body | values]}
      }
    end

    pipeline =
      Map.merge(
        %{id: "p", name: "types", tenant_id: nil},
        Runner.prepare([
          set.([
            %{
              "value" => "application/x-test",
              "to" => %{"in" => "response_headers", "name" => "Content-Type"}
            }
          ]),
          set.([
            %{
              "to" => %{"in" => "vars", "name" => "ct"},
              "from" => %{"in" => "response_headers", "name" => "content-type"}
            }
          ])
        ])
      )

    exchange = %{
      Runner.exchange(%{method: "GET", path: "/", headers: %{}})
      | response: %{status: 200, headers: %{"x-other" => "1"}}
    }

    result = Runner.run_body([pipeline], :response_body, ~s({"a":1}), nil, exchange)

    assert result.content_type == "application/x-test"
    assert result.exchange.vars["ct"] == "application/x-test"
    assert result.exchange.response.headers == %{"x-other" => "1"}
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
