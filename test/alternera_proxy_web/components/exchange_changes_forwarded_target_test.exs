defmodule AlterneraProxyWeb.Components.ExchangeChangesForwardedTargetTest do
  @moduledoc """
  `ExchangeChanges` takes the forwarded URL and Host from what the exchange
  recorded (`forwarded_url`, `forwarded_host`) first, and falls back to the
  pipeline executions only for an exchange recorded without them.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Components.ExchangeChanges

  @client_url "https://shop.example:443/orders"

  defp exchange(attrs) do
    headers = %{"Host" => "shop.example", "accept" => "*/*"}

    Map.merge(
      %{
        id: "01a10000-0000-7000-8000-0000000000f1",
        tenant_id: nil,
        method: "GET",
        url: @client_url,
        request_headers: headers,
        original_request: %{"method" => "GET", "url" => @client_url, "headers" => headers},
        forwarded_url: nil,
        forwarded_host: nil,
        request_storage_type: nil,
        request_body_size: 0,
        status_code: 200,
        response_headers: %{},
        response_storage_type: nil,
        response_body_size: 0,
        rewritten_bodies: nil
      },
      attrs
    )
  end

  defp execution(transformed_url) do
    %{
      id: "e1",
      pipeline: nil,
      pipeline_id: nil,
      original_url: "https://shop.example/orders",
      transformed_url: transformed_url,
      success: true,
      inserted_at: ~U[2026-10-06 12:00:00Z],
      summary: %{"steps" => []}
    }
  end

  defp forwarded_head(exchange, executions) do
    %{request: %{head: {:diff, _before, after_head, source}}} =
      ExchangeChanges.build(exchange, executions, :unmasked)

    {after_head, source}
  end

  test "the recorded forwarded URL and Host win over the executions" do
    exchange =
      exchange(%{
        forwarded_url: "http://10.0.0.5:8080/v2/orders",
        forwarded_host: "internal.example"
      })

    {after_head, source} =
      forwarded_head(exchange, [execution("https://elsewhere.example/orders")])

    assert source == :forwarded
    assert after_head.url == "http://10.0.0.5:8080/v2/orders"
    # Under the name the Host was recorded with, never another case.
    assert after_head.headers["Host"] == "internal.example"
    refute Map.has_key?(after_head.headers, "host")
  end

  test "a recorded URL without a recorded Host keeps the Host the client sent" do
    exchange = exchange(%{forwarded_url: "https://shop.example:443/v2/orders"})

    {after_head, :forwarded} = forwarded_head(exchange, [])

    assert after_head.url == "https://shop.example:443/v2/orders"
    assert after_head.headers["Host"] == "shop.example"
  end

  test "an exchange recorded without the columns falls back to the last execution" do
    {after_head, source} =
      forwarded_head(exchange(%{}), [execution("http://10.0.0.5:8080/orders")])

    assert source == :executions
    assert after_head.url == "http://10.0.0.5:8080/orders"
    # The Host the fallback URL implies.
    assert after_head.headers["Host"] == "10.0.0.5:8080"
  end

  test "without either, the forwarded URL is not recorded" do
    {after_head, source} = forwarded_head(exchange(%{}), [])

    assert source == :unknown
    assert after_head.url == nil
  end
end
