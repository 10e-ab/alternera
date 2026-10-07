defmodule ReactiveProxy.Plugins.ScriptExchangeTest do
  @moduledoc """
  A Script step reads the exchange (`req`, `res`, `vars`) and writes one
  target (`Plugins.Location`): the phase it runs in and the bodies it holds
  follow from what its text reads (`Script.Reads`), a value target takes
  any JSON value, and the request body is kept for a response step that
  reads it.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Plugins.Script

  @request %{
    headers: %{"X-User-Id" => "42", "Content-Type" => "application/json"},
    query_string: "page=2&tag=a&tag=b",
    url: "http://h/p?page=2&tag=a&tag=b"
  }

  defp step(direction, source, target) do
    settings = %{"direction" => direction, "language" => "lua", "source" => source}
    settings = if target, do: Map.put(settings, "target", target), else: settings
    %{"plugin" => "script", "settings" => settings}
  end

  defp pipeline(steps),
    do: %{id: "p", name: "s", tenant_id: nil, steps: Runner.prepare(steps)}

  defp init!(direction, source, target \\ nil) do
    {:ok, opts} = Script.init(step(direction, source, target)["settings"])
    opts
  end

  describe "phases from what the script reads" do
    test "a request step that never reads req.body runs on the head and holds no body" do
      opts = init!("request", "return req.headers['x-user-id']", %{"in" => "vars", "name" => "u"})
      assert Script.requirements(opts) == [:request]
      assert Script.exchange?(opts)
    end

    test "a step that reads or writes its own body runs in the body phase" do
      assert Script.requirements(init!("request", "return req.body")) == [:request_body]

      assert Script.requirements(init!("response", "return 'x'", %{"in" => "response_body"})) ==
               [:response_body]
    end

    test "a step that reads only its own body needs no view" do
      refute Script.exchange?(
               init!("response", "return string.upper(res.body), res.content_type")
             )

      assert Script.exchange?(init!("response", "return res.body .. vars.x"))
    end

    test "a response step reading req.body keeps the request body" do
      opts =
        init!("response", "return json.decode(req.body).ref", %{
          "in" => "response_headers",
          "name" => "X-Ref"
        })

      assert Script.keeps_request_body?(opts)
      assert Script.requirements(opts) == [:response]
      refute Script.keeps_request_body?(init!("response", "return res.body"))
    end

    test "a script the analysis cannot follow holds every body its direction allows" do
      opts = init!("response", "local r = req return r.headers['a']")
      assert Script.keeps_request_body?(opts)
      assert Script.requirements(opts) == [:response_body]
    end
  end

  test "a request step reads the headers and the query, and sets a table variable" do
    p =
      pipeline([
        step(
          "request",
          "return obj('user', req.headers['x-user-id'], 'tags', req.query.tag, 'page', req.query.page)",
          %{"in" => "vars", "name" => "who"}
        )
      ])

    {request, _, [outcome]} = Runner.run_request(p, @request)
    assert outcome.outcome == :applied

    assert %Jason.OrderedObject{values: [{"user", "42"}, {"tags", "a, b"}, {"page", "2"}]} =
             request.pipeline_vars["who"]
  end

  test "a response step reads the kept request body and a variable, and writes a header" do
    p =
      pipeline([
        step(
          "response",
          "return json.decode(req.body).ref .. '/' .. vars.n",
          %{"in" => "response_headers", "name" => "X-Ref"}
        )
      ])

    exchange = %{Runner.exchange(@request) | vars: %{"n" => 3}, request_body: ~s({"ref":"a"})}
    response = %{status: 200, headers: %{"content-type" => "text/plain"}}

    {response, [[%{outcome: :applied}]], _exchange} =
      Runner.run_response([p], response, exchange)

    assert response.headers["X-Ref"] == "a/3"
  end

  test "a body target is the whole body, never a path in it" do
    assert {:error, ["Script target: a script writes a whole body;" <> _]} =
             Script.init(
               step("response", "return 'x'", %{"in" => "response_body", "path" => "a"})[
                 "settings"
               ]
             )
  end

  test "a string target refuses a table" do
    capture_log(fn ->
      p = pipeline([step("request", "return {}", %{"in" => "request_headers", "name" => "X-A"})])
      assert {_request, _, [%{outcome: :failed}]} = Runner.run_request(p, @request)
    end)
  end

  test "a content type is ignored for a target that is not a body" do
    p = pipeline([step("request", "return 1, 'text/plain'", %{"in" => "vars", "name" => "v"})])
    assert {request, _, [%{outcome: :applied}]} = Runner.run_request(p, @request)
    assert request.pipeline_vars == %{"v" => 1}
  end

  test "nil leaves the target as it was" do
    p = pipeline([step("request", "return nil", %{"in" => "vars", "name" => "v"})])
    assert {request, _, [%{outcome: :skipped}]} = Runner.run_request(p, @request)
    refute Map.has_key?(request, :pipeline_vars)
  end
end
