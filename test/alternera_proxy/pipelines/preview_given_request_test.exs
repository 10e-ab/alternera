defmodule AlterneraProxy.Pipelines.PreviewGivenRequestTest do
  @moduledoc """
  A request typed over the recorded one (`Preview`'s `:inputs` `request`):
  the match and every step run on it, what it leaves out stays as
  recorded, and the response side stays the recorded response.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  @exchange %{
    id: "019a0000-0000-7000-8000-000000000002",
    tenant_id: @tenant,
    method: "GET",
    url: "https://api.example.com/orders?page=1",
    request_headers: %{"x-id" => "r1", "content-length" => "2"},
    status_code: 200,
    response_headers: %{"content-type" => "text/plain"},
    response_text_body: "upstream"
  }

  defp script(id, source, name),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "target" => %{"in" => "vars", "name" => name}
      }
    }

  defp pipeline(attrs \\ %{}) do
    Map.merge(
      %{
        id: "p1",
        name: "p1",
        tenant_id: @tenant,
        host_pattern: "api.example.com",
        conditions: [],
        before: [],
        implementation: [],
        after: [],
        on_error: []
      },
      attrs
    )
  end

  defp run(pipeline, request),
    do:
      Preview.run(pipeline, @exchange,
        body_transformations_enabled: true,
        inputs: %{request: request}
      )

  test "the steps read the method, url and headers given" do
    result =
      pipeline(%{
        before: [
          script("m", "return req.method", "method"),
          script("p", "return req.path", "path"),
          script("h", ~s|return req.headers["x-id"]|, "id")
        ]
      })
      |> run(%{
        method: "POST",
        url: "https://api.example.com/invoices",
        headers: %{"x-id" => "typed"}
      })

    assert result.variables.vars["method"] == "POST"
    assert result.variables.vars["path"] == "/invoices"
    assert result.variables.vars["id"] == "typed"
    assert result.request.before.method == "POST"
  end

  test "what the request leaves out stays as recorded" do
    result =
      pipeline(%{before: [script("h", ~s|return req.headers["x-id"]|, "id")]})
      |> run(%{method: "DELETE"})

    assert result.request.before.method == "DELETE"
    assert result.request.before.url == @exchange.url
    assert result.variables.vars["id"] == "r1"
  end

  test "the match runs on the request given" do
    assert %{match: %{matched?: true}} = run(pipeline(), %{})

    assert %{match: %{matched?: false, host?: false}} =
             run(pipeline(), %{url: "https://other.example.com/orders"})
  end

  test "a head given replaces the one a pipeline changed on the recording" do
    exchange =
      Map.put(@exchange, :original_request, %{
        "method" => "PUT",
        "url" => "https://api.example.com/first",
        "headers" => %{"x-id" => "client"}
      })

    result =
      pipeline(%{before: [script("h", ~s|return req.headers["x-id"]|, "id")]})
      |> Preview.run(exchange, inputs: %{request: %{url: "https://api.example.com/typed"}})

    assert result.request.before.method == "PUT"
    assert result.request.before.url == "https://api.example.com/typed"
    assert result.variables.vars["id"] == "client"
  end

  test "a body given goes through as the body, and its head says its length" do
    result = run(pipeline(), %{body: "typed"})

    assert result.request.before.headers["content-length"] == "5"
    assert %{body: "typed"} = result.passed.request
  end

  test "the response stays the recorded one" do
    upstream = %{"id" => "up", "plugin" => "upstream", "settings" => %{}}
    result = run(pipeline(%{implementation: [upstream]}), %{method: "POST"})

    assert result.response.before.status == 200
  end
end
