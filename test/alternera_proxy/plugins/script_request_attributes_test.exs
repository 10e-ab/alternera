defmodule AlterneraProxy.Plugins.ScriptRequestAttributesTest do
  @moduledoc """
  A pipeline reads the values its path template matched (spec 056 S3,
  FR-051, FR-074, `contracts/path-templates.md`): as Lua
  `req.path_params`, as the template `${path.<name>}` and as the location
  `{"in": "path", "name": …}`.

  The values are extracted when the pipeline is applied
  (`Runner.cascade_step/2`) and kept per pipeline,
  `ex.path_params[pipeline_id]` (D2). `${path}` stays the whole request
  path (D1). `req.method`, `req.path`, `req.request_id` and
  `req.timestamp` shipped with #300 (`ScriptRequestFactsTest`).
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner

  @request %{
    method: "GET",
    host: "h",
    path: "/parts/x%2Fy/lines/3",
    query_string: "",
    url: "http://h/parts/x%2Fy/lines/3",
    headers: %{},
    request_id: "req-7",
    client_ip: "10.0.0.9"
  }

  @template %{"type" => "path", "operator" => "template", "pattern" => "/parts/{id}/lines/{line}"}

  defp script(source, name),
    do: %{
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "target" => %{"in" => "vars", "name" => name}
      }
    }

  defp pipeline(id, conditions, before) do
    %{id: id, name: id, tenant_id: "t", priority: 100, conditions: conditions}
    |> Map.merge(
      Runner.prepare(
        %{before: before, implementation: [%{"plugin" => "upstream"}], after: []},
        %{tenant_id: "t", pipeline_id: id, pipeline_name: id}
      )
    )
  end

  defp vars(request), do: Map.get(request, :pipeline_vars, %{})

  test "a script reads req.path_params, decoded" do
    p =
      pipeline("p", [@template], [
        script(~s|return req.path_params.id .. "," .. req.path_params.line|, "seen")
      ])

    {request, _applied, _continue?} = Runner.cascade_step(p, @request)
    assert vars(request)["seen"] == "x/y,3"
  end

  test "req.path_params is an empty table in a pipeline with no template" do
    conditions = [%{"type" => "path", "operator" => "starts_with", "pattern" => "/parts"}]

    p =
      pipeline("p", conditions, [
        script(~s|return type(req.path_params) .. ":" .. tostring(next(req.path_params))|, "seen")
      ])

    {request, _applied, _continue?} = Runner.cascade_step(p, @request)
    assert vars(request)["seen"] == "table:nil"
  end

  test "an assignment to req.path_params changes nothing the next step reads" do
    p =
      pipeline("p", [@template], [
        script(~s|req.path_params.id = "other" return req.path_params.id|, "first"),
        script(~s|return req.path_params.id|, "second")
      ])

    {request, _applied, _continue?} = Runner.cascade_step(p, @request)
    assert vars(request)["second"] == "x/y"
  end

  test "${path.<name>} is the decoded value; ${path} the whole request path" do
    p =
      pipeline("p", [@template], [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [
              %{"type" => "headers", "set" => %{"X-Part" => "${path.id}|${path.line}|${path}"}}
            ]
          }
        }
      ])

    {request, _applied, _continue?} = Runner.cascade_step(p, @request)
    assert request.headers["X-Part"] == "x/y|3|/parts/x%2Fy/lines/3"
  end

  test "the location path reads one value" do
    p =
      pipeline("p", [@template], [
        %{
          "plugin" => "transform",
          "settings" => %{
            "source" => %{"in" => "path", "name" => "line"},
            "target" => %{"in" => "vars", "name" => "line"}
          }
        }
      ])

    {request, _applied, _continue?} = Runner.cascade_step(p, @request)
    assert vars(request)["line"] == "3"
  end

  test "the values are kept per pipeline, an outer pipeline's do not reach an inner one" do
    outer = pipeline("outer", [@template], [])

    inner =
      pipeline(
        "inner",
        [%{"type" => "path", "operator" => "template", "pattern" => "/parts/{part}/lines/{n}"}],
        [script(~s|return tostring(req.path_params.id) .. "," .. req.path_params.part|, "seen")]
      )

    {request, _applied, _continue?} = Runner.cascade_step(outer, @request)
    {request, _applied, _continue?} = Runner.cascade_step(inner, request)

    assert vars(request)["seen"] == "nil,x/y"

    assert Runner.exchange(request).path_params == %{
             "outer" => %{"id" => "x/y", "line" => "3"},
             "inner" => %{"part" => "x/y", "n" => "3"}
           }
  end

  test "a called pipeline reads none of its caller's values; the caller's come back after it" do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)

    set = fn name, value ->
      %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
      }
    end

    callee = %{
      id: "callee",
      name: "callee",
      tenant_id: tenant,
      before: [],
      implementation: [
        set.("X-In-Callee", "[${path.id}]"),
        %{
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => ~s|return tostring(next(req.path_params))|,
            "target" => %{"in" => "request_headers", "name" => "X-Callee-Seen"}
          }
        }
      ],
      after: [],
      on_error: []
    }

    :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee]})

    caller =
      %{id: "caller", name: "caller", tenant_id: tenant, priority: 100, conditions: [@template]}
      |> Map.merge(
        Runner.prepare(
          %{
            before: [
              %{"plugin" => "call", "id" => "call", "settings" => %{"pipeline_id" => "callee"}},
              set.("X-After", "[${path.id}]")
            ],
            implementation: [%{"plugin" => "upstream"}],
            after: []
          },
          %{tenant_id: tenant, pipeline_id: "caller", pipeline_name: "caller"}
        )
      )

    {request, _applied, _continue?} = Runner.cascade_step(caller, @request)

    assert request.headers["X-In-Callee"] == "[]"
    assert request.headers["X-Callee-Seen"] == "nil"
    assert request.headers["X-After"] == "[x/y]"
  end
end
