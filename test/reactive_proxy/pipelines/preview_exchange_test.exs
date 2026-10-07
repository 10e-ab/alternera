defmodule ReactiveProxy.Pipelines.PreviewExchangeTest do
  @moduledoc """
  The preview runs the phases in traffic order and shares the exchange
  between them (`Pipelines.Runner.exchange/1`), as the codecs do: a
  variable a request step sets is read by a response step, a header a body
  step writes shows in the head after, and a response step reading the
  request body sees it.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  defp exchange do
    %{
      id: "019a0000-0000-7000-8000-000000000001",
      tenant_id: @tenant,
      method: "POST",
      url: "https://api.example.com/orders",
      request_headers: %{"content-type" => "application/json", "x-trace" => "t-1"},
      request_text_body: ~s({"ref":"a"}),
      request_body_size: 11,
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"id":"r-9"})
    }
  end

  defp transform(source, target) do
    %{"plugin" => "transform", "settings" => %{"source" => source, "target" => target}}
  end

  # `sections`: `on_request` and `on_response` step lists.
  defp run(sections) do
    Preview.run(
      Map.merge(
        %{
          id: "p",
          name: "orders",
          tenant_id: @tenant,
          host_pattern: "api.example.com",
          conditions: []
        },
        sections
      ),
      exchange(),
      body_transformations_enabled: true,
      body_cap: 1_000
    )
  end

  test "a variable set on the request is read on the response" do
    result =
      run(%{
        on_request: [
          transform(%{"in" => "request_headers", "name" => "x-trace"}, %{
            "in" => "vars",
            "name" => "trace"
          })
        ],
        on_response: [
          transform(%{"in" => "vars", "name" => "trace"}, %{
            "in" => "response_headers",
            "name" => "x-trace-echo"
          })
        ]
      })

    assert result.response.after.headers["x-trace-echo"] == "t-1"
  end

  test "headers written by body steps show in the heads after" do
    result =
      run(%{
        on_request: [
          transform(%{"in" => "request_body", "path" => "ref"}, %{
            "in" => "request_headers",
            "name" => "X-Ref"
          })
        ],
        on_response: [
          transform(%{"in" => "response_body", "path" => "id"}, %{
            "in" => "response_headers",
            "name" => "X-Id"
          })
        ]
      })

    assert result.request.after.headers["X-Ref"] == "a"
    assert result.response.after.headers["X-Id"] == "r-9"
  end

  test "a response step reads the request body" do
    result =
      run(%{
        on_response: [
          transform(%{"in" => "request_body", "path" => "ref"}, %{
            "in" => "response_headers",
            "name" => "X-Ref"
          })
        ]
      })

    assert result.response.after.headers["X-Ref"] == "a"
  end
end
