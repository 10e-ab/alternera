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

  alias AlterneraProxy.HttpUtils
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugins.Rewrite

  defp rewrite(set),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  # The settings as the runner hands them to the plugin: with the direction
  # of the step's section (`Runner.prepare/2` injects it).
  defp settings(direction, set), do: Map.put(rewrite(set)["settings"], "direction", direction)

  # Whether a step asks for the exchange: its signature answers
  # (`Plugin.CallAdapter.flag/4`).
  defp exchange?(direction, set) do
    settings = settings(direction, set)
    {:ok, opts} = Rewrite.init(settings)
    CallAdapter.flag(Rewrite, :exchange?, opts, CallAdapter.extras(Rewrite, settings))
  end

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

  # A call/3 step reads and writes through the exchange view, so any step
  # with a rewrite asks for it (`Plugin.Signature.exchange?/1`), whatever
  # its values name.
  test "a step with a rewrite asks for the exchange on either side" do
    assert exchange?("response", %{"X-A" => "1"})
    assert exchange?("response", %{"X-A" => "${var.a}"})
    assert exchange?("request", %{"X-A" => "${var.a}"})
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
end
