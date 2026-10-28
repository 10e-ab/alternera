defmodule AlterneraProxy.Plugins.RewriteVariablesTest do
  @moduledoc """
  `${var.<name>}` in a Rewrite value: the exchange variable, set by an
  earlier step, on the request (where the variables ride on the request)
  and on the response (from the exchange view, asked for only by a step
  whose values name one). A JSON value is written as JSON text, a variable
  no step set as nothing. On the response `${path}`, `${method}`,
  `${request_id}` and `${client_ip}` read the request as forwarded, as a
  Respond there does.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Rewrite
  alias AlterneraProxy.Proxy.HttpUtils

  defp rewrite(set),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  # The settings as the runner hands them to the plugin: with the direction
  # of the step's section (`Runner.prepare/2` injects it).
  defp settings(direction, set), do: Map.put(rewrite(set)["settings"], "direction", direction)

  defp pipeline(sections),
    do: Map.merge(%{id: "p", name: "r", tenant_id: nil}, Runner.prepare(sections))

  test "resolve_variables/2 reads the exchange's variables" do
    data = %{pipeline_vars: %{"user" => "ann", "ids" => [1, 2]}}

    assert HttpUtils.resolve_variables("u=${var.user};${var.ids};${var.none}", data) ==
             "u=ann;[1,2];"

    assert HttpUtils.resolve_variables("${var.user}", %{}) == ""
  end

  test "on the request, a variable an earlier step set" do
    p = pipeline(%{on_receive: [rewrite(%{"X-User" => "${var.user}"})]})
    request = %{headers: %{}, pipeline_vars: %{"user" => "ann"}}

    %Runner.Result{status: :cont, message: request} = Runner.run_request(p, request)
    assert request.headers["X-User"] == "ann"
  end

  test "on the response, from the exchange" do
    p = pipeline(%{on_send: [rewrite(%{"X-Trace" => "t=${var.trace}"})]})
    exchange = %{Runner.exchange(%{headers: %{}}) | vars: %{"trace" => "t-1"}}

    %Runner.Result{status: :cont, message: response} =
      Runner.run_response([p], %{status: 200, headers: %{}}, exchange)

    assert response.headers["X-Trace"] == "t=t-1"
    refute Map.has_key?(response, :pipeline_vars)
  end

  test "only a response step whose values name a variable asks for the exchange" do
    {:ok, plain} = Rewrite.init(settings("response", %{"X-A" => "1"}))
    {:ok, named} = Rewrite.init(settings("response", %{"X-A" => "${var.a}"}))
    {:ok, request} = Rewrite.init(settings("request", %{"X-A" => "${var.a}"}))

    refute Rewrite.exchange?(plain)
    assert Rewrite.exchange?(named)
    refute Rewrite.exchange?(request)
  end

  test "on the response, the request facts of the request as forwarded" do
    p =
      pipeline(%{
        on_receive: [
          %{
            "plugin" => "rewrite",
            "settings" => %{"rewrites" => [%{"type" => "rewrite", "new_path" => "/v2/orders"}]}
          }
        ],
        on_send: [rewrite(%{"X-Facts" => "${path}|${method}|${request_id}|${client_ip}"})]
      })

    request = %{
      method: "POST",
      path: "/orders",
      url: "http://h/orders",
      headers: %{},
      request_id: "req-7",
      client_ip: "10.0.0.9"
    }

    %Runner.Result{message: forwarded} = Runner.run_request(p, request)

    for response <- [
          %{status: 200, headers: %{}},
          %AlterneraProxy.Proxy.Response{status: 200, headers: %{}}
        ] do
      %Runner.Result{status: :cont, message: response} =
        Runner.run_response([p], response, Runner.exchange(forwarded))

      # A `Response` struct's header values are lists.
      assert List.wrap(response.headers["X-Facts"]) == ["/v2/orders|POST|req-7|10.0.0.9"]
      refute Map.has_key?(response, :path)
      refute Map.has_key?(response, :method)
    end
  end

  test "a response step naming a request fact asks for the exchange; ${timestamp} does not" do
    for name <- ~w(path method request_id client_ip) do
      {:ok, opts} = Rewrite.init(settings("response", %{"X-A" => "${#{name}}"}))
      assert Rewrite.exchange?(opts)
    end

    {:ok, timestamp} = Rewrite.init(settings("response", %{"X-A" => "${timestamp}"}))
    refute Rewrite.exchange?(timestamp)
  end
end
