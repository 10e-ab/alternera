defmodule AlterneraProxy.Plugins.ScriptExchangeTest do
  @moduledoc """
  A Script step reads the exchange (`req`, `res`, `vars`) and writes one
  target (`Plugin.Location`): the phase it runs in and the bodies it holds
  follow from what its text reads (`Script.Reads`), a value target takes
  any JSON value, and the request body is kept for a response step that
  reads it.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Script
  alias AlterneraProxy.ScriptStep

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

  # The section is the step's direction; the stored step names none.
  defp pipeline(steps, extra \\ %{}) do
    sections =
      Enum.group_by(steps, &section_of/1, fn step ->
        update_in(step, ["settings"], &Map.delete(&1, "direction"))
      end)

    Map.merge(%{id: "p", name: "s", tenant_id: nil}, extra)
    |> Map.merge(Runner.prepare(sections))
  end

  defp section_of(%{"settings" => %{"direction" => "response"}}), do: :on_send
  defp section_of(_step), do: :on_receive

  defp reads_any?(opts), do: Script.__signature__(opts.settings).reads_any

  defp init!(direction, source, target \\ nil) do
    {:ok, opts} = ScriptStep.init(step(direction, source, target)["settings"])
    opts
  end

  describe "phases from what the script reads" do
    test "a request step that never reads req.body runs on the head and holds no body" do
      opts = init!("request", "return req.headers['x-user-id']", %{"in" => "vars", "name" => "u"})
      assert ScriptStep.requirements(opts) == [:request]
      assert ScriptStep.flag(:exchange?, opts)
    end

    test "a step that reads or writes its own body runs in the body phase" do
      assert ScriptStep.requirements(init!("request", "return req.body")) == [:request_body]

      assert ScriptStep.requirements(init!("response", "return 'x'", %{"in" => "response_body"})) ==
               [:response_body]
    end

    # The step's signature reads the whole exchange (`reads_any`) only when
    # its text reaches beyond its own body and content type.
    test "a step that reads only its own body needs no view" do
      refute reads_any?(init!("response", "return string.upper(res.body), res.content_type"))
      assert reads_any?(init!("response", "return res.body .. vars.x"))
    end

    test "a response step reading req.body keeps the request body" do
      opts =
        init!("response", "return json.decode(req.body).ref", %{
          "in" => "response_headers",
          "name" => "X-Ref"
        })

      assert ScriptStep.flag(:keeps_request_body?, opts)
      assert ScriptStep.requirements(opts) == [:response]
      refute ScriptStep.flag(:keeps_request_body?, init!("response", "return res.body"))
    end

    test "a script the analysis cannot follow holds every body its direction allows" do
      opts = init!("response", "local r = req return r.headers['a']")
      assert ScriptStep.flag(:keeps_request_body?, opts)
      assert ScriptStep.requirements(opts) == [:response_body]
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

    %{message: request, outcomes: [outcome]} = Runner.run_request(p, @request)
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

    %{message: response, outcomes: [[%{outcome: :applied}]]} =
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
      p =
        pipeline([
          step("request", "return {}", %{"in" => "request_headers", "name" => "X-A"})
          |> Map.put("on_error", "continue")
        ])

      assert %{outcomes: [%{outcome: :failed}]} = Runner.run_request(p, @request)
    end)
  end

  test "a content type is ignored for a target that is not a body" do
    p = pipeline([step("request", "return 1, 'text/plain'", %{"in" => "vars", "name" => "v"})])
    assert %{message: request, outcomes: [%{outcome: :applied}]} = Runner.run_request(p, @request)
    assert request.pipeline_vars == %{"v" => 1}
  end

  test "nil leaves the target as it was" do
    p = pipeline([step("request", "return nil", %{"in" => "vars", "name" => "v"})])
    assert %{message: request, outcomes: [%{outcome: :skipped}]} = Runner.run_request(p, @request)
    refute Map.has_key?(request, :pipeline_vars)
  end

  describe "pipeline.call" do
    # The callee comes from the engine's cache (`Pipelines.CallTargets`); each
    # test has a tenant of its own.
    setup do
      tenant = "tenant-#{System.unique_integer([:positive])}"
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
      %{tenant: tenant}
    end

    defp cache(tenant, pipelines),
      do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

    # The callee's steps as its own Implementation (a call runs those).
    defp tax(tenant, steps) do
      %{
        id: "tax-id",
        name: "tax",
        tenant_id: tenant,
        before: [],
        implementation: steps,
        after: [],
        on_error: []
      }
    end

    defp set_header(name, value),
      do: %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
      }

    defp caller(tenant, source, target \\ %{"in" => "vars", "name" => "out"}),
      do: pipeline([step("request", source, target)], %{tenant_id: tenant, id: "caller-id"})

    test "runs the pipeline on the exchange, and the script reads what it left", %{tenant: t} do
      cache(t, [tax(t, [set_header("X-Tax", "1")])])
      p = caller(t, ~s|pipeline.call("tax") return req.headers["x-tax"]|)

      result = Runner.run_request(p, @request)
      assert result.status == :cont
      assert result.message.pipeline_vars == %{"out" => "1"}
      # The callee's write stays: the request goes on with it.
      assert result.message.headers["X-Tax"] == "1"

      assert [%{outcome: :applied, calls: [%{outcome: :called, calls: [%{outcome: :applied}]}]}] =
               result.outcomes
    end

    test "returns true, and a call by id works as one by name", %{tenant: t} do
      cache(t, [tax(t, [set_header("X-Tax", "1")])])
      p = caller(t, ~s|return tostring(pipeline.call("tax-id"))|)
      assert Runner.run_request(p, @request).message.pipeline_vars == %{"out" => "true"}
    end

    test "the call runs on the exchange as the step started it, not the script's edits",
         %{tenant: t} do
      # The callee copies X-User-Id into another header (its variables are
      # its own).
      copy = %{
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
          "target" => %{"in" => "request_headers", "name" => "X-Seen"}
        }
      }

      cache(t, [tax(t, [copy])])

      p =
        caller(
          t,
          ~s|req.headers["x-user-id"] = "edited" pipeline.call("tax") return req.headers["x-seen"]|
        )

      assert Runner.run_request(p, @request).message.pipeline_vars["out"] == "42"
    end

    test "in a body phase, the script reads the content type the callee left", %{tenant: t} do
      # The callee writes a JSON body of a vendor type.
      vendor = %{
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|return '{"a":1}', 'application/vnd.api+json'|
        }
      }

      cache(t, [tax(t, [vendor])])

      p =
        pipeline(
          [step("request", ~s|pipeline.call("tax") return req.content_type|, nil)],
          %{tenant_id: t, id: "caller-id"}
        )

      result = Runner.run_body([p], :request_body, "x", "text/plain", Runner.exchange(@request))
      assert result.body == "application/vnd.api+json"

      # A body json.encode makes after the call is compared with that type,
      # not the one the step got: JSON already, so the vendor type stays.
      p =
        pipeline(
          [
            step(
              "request",
              ~s|pipeline.call("tax") return json.encode(json.decode(req.body))|,
              nil
            )
          ],
          %{tenant_id: t, id: "caller-id"}
        )

      result = Runner.run_body([p], :request_body, "x", "text/plain", Runner.exchange(@request))
      assert result.body == ~s({"a":1})
      assert result.content_type == "application/vnd.api+json"
    end

    test "a failed call raises in the script and fails the step with the callee's error",
         %{tenant: t} do
      fail = %{"plugin" => "fail", "settings" => %{"type" => "tax_down", "message" => "no tax"}}
      cache(t, [tax(t, [fail])])

      capture_log(fn ->
        result = Runner.run_request(caller(t, ~s|pipeline.call("tax") return "x"|), @request)
        assert result.status == :error
        assert result.error.type == "tax_down"
        assert result.error.message == "no tax"
      end)
    end

    test "a script may catch a failed call with pcall", %{tenant: t} do
      cache(t, [])

      p =
        caller(
          t,
          ~s|local ok, e = pcall(pipeline.call, "missing") if ok then return "y" end return "caught"|
        )

      assert Runner.run_request(p, @request).message.pipeline_vars == %{"out" => "caught"}
    end

    test "a missing pipeline is not_found", %{tenant: t} do
      cache(t, [])

      capture_log(fn ->
        result = Runner.run_request(caller(t, ~s|pipeline.call("nope") return "x"|), @request)
        assert result.error.type == "not_found"
      end)
    end

    test "the call counts against the step's time", %{tenant: t} do
      slow = %{
        "plugin" => "script",
        "settings" => %{
          "source" => "while true do end",
          "target" => %{"in" => "vars", "name" => "z"}
        }
      }

      cache(t, [tax(t, [slow])])

      p =
        pipeline(
          [
            step("request", ~s|pipeline.call("tax") while true do end|, %{
              "in" => "vars",
              "name" => "out"
            })
            |> Map.put("timeout_ms", 200)
          ],
          %{tenant_id: t, id: "caller-id"}
        )

      capture_log(fn ->
        result = Runner.run_request(p, @request)
        assert result.status == :error
        assert result.error.type == "timeout"
      end)
    end
  end
end
