defmodule AlterneraProxyWeb.Components.HttpExchangeUrlDisplayTest do
  @moduledoc """
  The URL shown for a recorded exchange must not carry its query string.

  The original bug: the monitor's URL column (and the URL field in the expanded
  details) rendered `exchange.url` verbatim, query string included. Query
  params are masked — `mask_sensitive_data_with_list(.., :query_params)` in the
  "Query Parameters" section honours the tenant's `mask_query_params` patterns
  — but the URL is not, so a tenant that masked `token` still saw
  `?token=<secret>` in plain text one line above the masked value. Stripping at
  render keeps the masked section the only place query params are shown.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.HttpExchangeComponents

  @secret_url "https://api-dev.example.com:443/v1/translate/supported-languages?token=s3cr3t&hello=true"

  describe "display_url/1" do
    test "drops the query string" do
      assert HttpExchangeComponents.display_url(@secret_url) ==
               "https://api-dev.example.com:443/v1/translate/supported-languages"
    end

    test "leaves a URL without a query string untouched" do
      url = "https://api.example.com/v1/things"

      assert HttpExchangeComponents.display_url(url) == url
    end

    test "drops a trailing bare ? that carries no params" do
      assert HttpExchangeComponents.display_url("https://api.example.com/x?") ==
               "https://api.example.com/x"
    end

    test "splits on the first ? so an encoded ? in the query cannot survive" do
      assert HttpExchangeComponents.display_url("https://api.example.com/x?a=1?2&b=3") ==
               "https://api.example.com/x"
    end

    test "keeps a path that contains an encoded question mark" do
      url = "https://api.example.com/search%3Fnot-a-query"

      assert HttpExchangeComponents.display_url(url) == url
    end

    test "passes through non-binaries rather than crashing the row" do
      assert HttpExchangeComponents.display_url(nil) == nil
    end
  end

  describe "the rendered table row" do
    test "shows neither the query string nor the secret, in text or tooltip" do
      html = render_table(@secret_url)

      refute html =~ "s3cr3t"
      refute html =~ "token="
      refute html =~ "hello=true"

      assert html =~ "https://api-dev.example.com:443/v1/translate/supported-languages"
    end
  end

  defp render_table(url) do
    exchange = %{
      id: "11111111-1111-1111-1111-111111111111",
      url: url,
      method: "GET",
      status_code: 200,
      requested_at: ~U[2026-07-22 13:02:38Z],
      duration_ms: 418,
      response_size: 10,
      client_protocol: "HTTP/1.1",
      server_protocol: "HTTP/1.1"
    }

    render_component(&HttpExchangeComponents.http_exchange_table/1,
      stream: [exchange],
      displayed_count: 1,
      masking_enabled: true,
      mask_query_params: ["token"]
    )
  end
end
