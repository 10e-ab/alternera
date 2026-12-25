defmodule Alternera.Plugins.ScriptRequestFactsTest do
  @moduledoc """
  A script's `req` carries the request facts a template resolves
  (`req.path`, `req.method`, `req.request_id`, `req.timestamp`,
  `req.client_ip`; `HttpUtils.request_fact/2`): the same values `${path}`
  and its siblings give at the same step, after an earlier Rewrite of the
  path, in a request, a response, an On error and a stream script, and an
  assignment to one changes nothing.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Runner
  alias Alternera.ScriptStep

  @request %{
    method: "POST",
    host: "h",
    path: "/orders",
    query_string: "page=2",
    url: "http://h/orders?page=2",
    headers: %{"content-type" => "application/json"},
    request_id: "req-7",
    client_ip: "10.0.0.9"
  }

  # The facts as one string, so a header or a variable can carry them.
  @facts_source """
  return req.path .. "|" .. req.method .. "|" .. req.request_id .. "|" ..
    math.type(req.timestamp) .. ":" .. req.timestamp .. "|" .. req.client_ip
  """

  # What a template gives at the same step, for the same facts.
  @facts_template "${path}|${method}|${request_id}|integer:${timestamp}|${client_ip}"

  defp script(source, target) do
    settings = %{"language" => "lua", "source" => source}
    settings = if target, do: Map.put(settings, "target", target), else: settings
    %{"plugin" => "script", "settings" => settings}
  end

  defp set(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp new_path(path),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "rewrite", "new_path" => path}]}
    }

  defp var(name), do: %{"in" => "vars", "name" => name}

  defp pipeline(sections) do
    %{id: "p", name: "p", tenant_id: "t", priority: 100, continue: false}
    |> Map.merge(
      Runner.prepare(sections, %{tenant_id: "t", pipeline_id: "p", pipeline_name: "p"})
    )
  end

  setup do
    %{started: System.system_time(:second)}
  end

  # The timestamp is the clock's while the test ran, however long that took;
  # the rest must match exactly.
  defp assert_facts(value, expected_path, started) do
    assert [path, "POST", "req-7", "integer:" <> ts, "10.0.0.9"] = String.split(value, "|")
    assert path == expected_path
    assert String.to_integer(ts) in started..System.system_time(:second)//1
  end

  defp same_but_time(a, b) do
    strip = fn s -> s |> String.split("|") |> List.delete_at(3) end
    assert strip.(a) == strip.(b)
  end

  test "a request script reads the facts, the path as a template gives it after a Rewrite", ctx do
    p =
      pipeline(%{
        on_receive: [
          new_path("/v2/orders"),
          script(@facts_source, var("facts")),
          set("X-Facts", @facts_template)
        ]
      })

    %{message: request, outcomes: outcomes} = Runner.run_request(p, @request)
    assert Enum.all?(outcomes, &(&1.outcome == :applied))

    facts = request.pipeline_vars["facts"]
    assert_facts(facts, "/v2/orders", ctx.started)
    same_but_time(facts, request.headers["X-Facts"])
  end

  test "a request script that assigns to the facts changes nothing" do
    p =
      pipeline(%{
        on_receive: [
          script(
            ~s(req.path = "/x" req.method = "PUT" req.request_id = "r" return req.path),
            var("seen")
          ),
          script("return req.path .. ' ' .. req.method .. ' ' .. req.request_id", var("after")),
          set("X-Path", "${path} ${method}")
        ]
      })

    %{message: request} = Runner.run_request(p, @request)
    assert request.pipeline_vars["seen"] == "/x"
    assert request.pipeline_vars["after"] == "/orders POST req-7"
    assert request.path == "/orders"
    assert request.method == "POST"
    assert request.headers["X-Path"] == "/orders POST"
  end

  test "reading the facts holds no body" do
    settings = %{
      "direction" => "request",
      "language" => "lua",
      "source" => @facts_source,
      "target" => var("facts")
    }

    {:ok, opts} = ScriptStep.init(settings)
    assert ScriptStep.requirements(opts) == [:request]
    assert ScriptStep.flag(:exchange?, opts)

    {:ok, response} = ScriptStep.init(%{settings | "direction" => "response"})
    refute ScriptStep.flag(:keeps_request_body?, response)
  end

  test "a response script reads the request's facts as forwarded, as a Respond there does", ctx do
    p =
      pipeline(%{
        on_receive: [new_path("/v2/orders")],
        on_send: [
          script(@facts_source, var("facts")),
          %{
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "${var.facts}~" <> @facts_template}
          }
        ]
      })

    %{message: forwarded} = Runner.run_request(p, @request)
    exchange = Runner.exchange(forwarded)
    response = %{status: 200, headers: %{"content-type" => "text/plain"}}

    # A Respond on the response resolves its template against the same
    # request. It replaces the response as it stands, so the script's
    # value reaches it through a variable.
    assert %{answer: %{body: answered}} = Runner.run_response([p], response, exchange)

    [from_script, from_template] = String.split(answered, "~")
    assert_facts(from_script, "/v2/orders", ctx.started)
    same_but_time(from_script, from_template)
  end

  test "an On error script reads the facts", ctx do
    p =
      pipeline(%{
        on_receive: [
          new_path("/v2/orders"),
          %{"plugin" => "fail", "settings" => %{"type" => "failed", "message" => "boom"}}
        ],
        on_error: [
          script(@facts_source, var("facts")),
          %{
            "plugin" => "respond",
            "settings" => %{"status" => 500, "body" => "${var.facts}~" <> @facts_template}
          }
        ]
      })

    {request, applied, _continue?} = Runner.cascade_step(p, @request)
    {request, _applied} = Runner.finish_cascade(request, [applied])

    assert %{status: :respond, answer: %{body: body}} = request.pipeline_result
    [from_script, from_template] = String.split(body, "~")
    assert_facts(from_script, "/v2/orders", ctx.started)
    same_but_time(from_script, from_template)
  end

  describe "the client certificate" do
    @cert %{
      subject: "O=Acme,CN=orders",
      issuer: "CN=Partner CA",
      common_name: "orders",
      sans: ["orders.acme.test", "ops@acme.test"],
      serial: "42",
      fingerprint: "ab12",
      not_after: "2027-11-03T00:00:00Z"
    }

    test "a script and a template read the verified identity" do
      p =
        pipeline(%{
          on_receive: [
            script(
              "return req.client_cert.common_name .. '|' .. req.client_cert.sans[2]",
              var("seen")
            ),
            set("X-Client", "${client_cert.subject}|${client_cert.sans}|${client_cert.nope}")
          ]
        })

      %{message: request} = Runner.run_request(p, Map.put(@request, :client_cert, @cert))
      assert request.pipeline_vars["seen"] == "orders|ops@acme.test"
      assert request.headers["X-Client"] == "O=Acme,CN=orders|orders.acme.test,ops@acme.test|"
    end

    test "without a certificate the script sees nil and a template reads empty" do
      p =
        pipeline(%{
          on_receive: [
            script("return tostring(req.client_cert == nil)", var("none")),
            set("X-Client", "[${client_cert.common_name}]")
          ]
        })

      %{message: request} = Runner.run_request(p, @request)
      assert request.pipeline_vars["none"] == "true"
      assert request.headers["X-Client"] == "[]"
    end
  end

  describe "a stream script" do
    @each """
    function each(record)
      return obj("id", record.id, "path", req.path, "method", req.method,
        "request_id", req.request_id, "client_ip", req.client_ip,
        "ts", math.type(req.timestamp))
    end
    """

    test "streams and reads the facts" do
      p = pipeline(%{on_receive: [new_path("/v2/orders"), script(@each, nil)]})
      %{message: request} = Runner.run_request(p, @request)
      exchange = Runner.exchange(request)

      # It streams: the plan holds no body.
      assert {:stream, %{filters: filters}} =
               Runner.plan_body([p], :request_body, exchange, "application/json")

      {first, filters} = Runner.stream_start(filters)
      {out, filters} = Runner.stream_chunk(filters, ~s([{"id":1}]))
      {last, _summaries} = Runner.stream_finish(filters)

      assert [%{} = record] = Jason.decode!(IO.iodata_to_binary([first, out, last]))

      assert record == %{
               "id" => 1,
               "path" => "/v2/orders",
               "method" => "POST",
               "request_id" => "req-7",
               "client_ip" => "10.0.0.9",
               "ts" => "integer"
             }
    end
  end
end
