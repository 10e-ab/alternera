defmodule AlterneraProxy.Proxy.HttpUtilsResolveVariablesTest do
  @moduledoc """
  `HttpUtils.resolve_variables/2` substitutes the `${…}` placeholders a
  rewritten header value may carry. A value without `${` is returned as it
  came, without a pass per placeholder.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Plugins.JsonPath
  alias AlterneraProxy.Proxy.HttpUtils

  @data %{client_ip: "10.1.2.3", request_id: "req-1", method: "POST", path: "/api"}

  test "a value without a placeholder is returned unchanged" do
    for value <- ["1", "", "plain value", "$5 off", "{client_ip}", "$ {client_ip}"] do
      assert HttpUtils.resolve_variables(value, @data) == value
    end
  end

  test "each placeholder is substituted" do
    assert HttpUtils.resolve_variables("${client_ip}", @data) == "10.1.2.3"
    assert HttpUtils.resolve_variables("${request_id}", @data) == "req-1"
    assert HttpUtils.resolve_variables("${method}", @data) == "POST"
    assert HttpUtils.resolve_variables("${path}", @data) == "/api"

    assert HttpUtils.resolve_variables("${timestamp}", @data) =~ ~r/^\d+$/
  end

  test "placeholders inside a longer value, repeated, and with defaults" do
    assert HttpUtils.resolve_variables("ip=${client_ip}; ip2=${client_ip}", @data) ==
             "ip=10.1.2.3; ip2=10.1.2.3"

    assert HttpUtils.resolve_variables("${client_ip} ${method} ${path}", %{}) ==
             "unknown GET /"

    assert HttpUtils.resolve_variables("${request_id}", %{}) =~ ~r/^req-\d+-\d+$/
  end

  test "an unknown placeholder is left as written" do
    assert HttpUtils.resolve_variables("${unknown} ${client_ip}", @data) ==
             "${unknown} 10.1.2.3"
  end

  test "${error.outputs.<name>} reads what a failed step's To rows selected" do
    error =
      Error.new("http_status", "the call answered 404",
        status: 404,
        outputs: %{"st" => 404, "headers.etag" => "\"v1\"", "h" => %{"a" => "1"}}
      )

    data = Map.put(@data, :pipeline_error, error)

    assert HttpUtils.resolve_variables("${error.status}/${error.outputs.st}", data) == "404/404"
    assert HttpUtils.resolve_variables("${error.outputs.headers.etag}", data) == "\"v1\""
    assert HttpUtils.resolve_variables("${error.outputs.h}", data) == ~s({"a":"1"})
    assert HttpUtils.resolve_variables("[${error.outputs.missing}]", data) == "[]"
    # Outside a catch or On error there is nothing.
    assert HttpUtils.resolve_variables("[${error.outputs.st}]", @data) == "[]"
  end

  test "${error.step}, ${error.request} and ${error.response} read whole or at a path" do
    {:ok, body} = JsonPath.decode(~s({"error":{"code":403,"message":"key not valid"}}))

    error =
      Error.new("http_status", "the call answered 403",
        status: 403,
        step: %{"id" => "call-google", "pipeline_name" => "api"},
        request: %{"method" => "GET", "url" => "https://s:443/v2", "query" => %{}},
        response: %{"status" => 403, "body" => body}
      )

    data = Map.put(@data, :pipeline_error, error)
    resolve = &HttpUtils.resolve_variables(&1, data)

    assert resolve.("${error.step.pipeline_name} / ${error.step.id}") == "api / call-google"
    assert resolve.("${error.request.method} ${error.request.url}") == "GET https://s:443/v2"
    assert resolve.("${error.response.body.error.message}") == "key not valid"
    assert resolve.("${error.response.status}") == "403"

    assert resolve.("${error.response.body}") ==
             ~s({"error":{"code":403,"message":"key not valid"}})

    assert resolve.("[${error.response.missing}]") == "[]"
    assert HttpUtils.resolve_variables("[${error.step.id}]", @data) == "[]"
  end

  test "${var.<name>.<path>} reads inside a variable" do
    {:ok, order} =
      JsonPath.decode(~s({"status":"shipped","items":[{"sku":"a","n":2}]}))

    data =
      Map.put(@data, :pipeline_vars, %{
        "order" => order,
        "h" => %{"etag" => "\"v1\""},
        "text" => ~s({"a":{"b":"c"}}),
        "plain" => "${var.order.status}"
      })

    resolve = &HttpUtils.resolve_variables(&1, data)

    assert resolve.("${var.order.status}") == "shipped"
    assert resolve.("${var.order.items.0.sku}/${var.order.items.0.n}") == "a/2"
    assert resolve.("${var.order.items.0}") == ~s({"sku":"a","n":2})
    assert resolve.("${var.h.etag}") == "\"v1\""
    assert resolve.("${var.text.a.b}") == "c"
    assert resolve.("[${var.order.missing}] [${var.nope.a}]") == "[] []"
    # Without a path, as before; a value is never read as a template.
    assert resolve.("${var.plain}") == "${var.order.status}"
    assert resolve.("${var.order.}") == ~s({"status":"shipped","items":[{"sku":"a","n":2}]})
  end

  test "a value that is not a binary is returned unchanged" do
    assert HttpUtils.resolve_variables(42, @data) == 42
    assert HttpUtils.resolve_variables(nil, @data) == nil
    assert HttpUtils.resolve_variables(["a"], @data) == ["a"]
  end
end
