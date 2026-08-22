defmodule ReactiveProxyWeb.ProxyMonitor.HttpTabFiltersTest do
  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.ProxyMonitor.HttpTab

  @empty_filters %{
    "methods" => [],
    "url" => "",
    "status" => "",
    "protocol" => "",
    "client_protocol" => "",
    "direction" => "",
    "response_time_min" => "",
    "response_time_max" => "",
    "body" => "",
    "headers" => "",
    "query_params" => "",
    "request_body_size" => "",
    "response_body_size" => ""
  }

  defp make_exchange(overrides \\ %{}) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        method: "GET",
        url: "https://example.com/api/test",
        status_code: 200,
        response_time_us: 50,
        upstream_protocol: "HTTP/2",
        client_protocol: "HTTP/1.1",
        request_headers: %{"content-type" => "application/json"},
        response_headers: %{"content-type" => "text/html"},
        query_params: %{"page" => "1"},
        request_body_preview: nil,
        response_body_preview: nil,
        request_body_size: 0,
        response_body_size: 1024
      },
      overrides
    )
  end

  defp passes?(exchange, filters) do
    merged = Map.merge(@empty_filters, filters)
    filters_lc = HttpTab.precompute_lowercase_filters(merged)
    HttpTab.exchange_passes_filters?(exchange, merged, filters_lc)
  end

  describe "no filters" do
    test "exchange passes with empty filters" do
      assert passes?(make_exchange(), %{})
    end
  end

  describe "method filter" do
    test "matches when method is in list" do
      assert passes?(make_exchange(%{method: "GET"}), %{"methods" => ["GET", "POST"]})
    end

    test "rejects when method is not in list" do
      refute passes?(make_exchange(%{method: "DELETE"}), %{"methods" => ["GET", "POST"]})
    end
  end

  describe "url filter" do
    test "matches case-insensitively" do
      assert passes?(make_exchange(%{url: "https://Example.com/API"}), %{"url" => "example"})
    end

    test "rejects when url does not contain filter" do
      refute passes?(make_exchange(%{url: "https://other.com"}), %{"url" => "example"})
    end
  end

  describe "status filter" do
    test "matches single status code" do
      assert passes?(make_exchange(%{status_code: 200}), %{"status" => "200"})
    end

    test "matches pipe-separated status codes" do
      assert passes?(make_exchange(%{status_code: 404}), %{"status" => "200|404"})
    end

    test "rejects non-matching status code with pipe OR" do
      refute passes?(make_exchange(%{status_code: 500}), %{"status" => "200|404"})
    end
  end

  describe "url filter with OR" do
    test "matches first term" do
      assert passes?(make_exchange(%{url: "https://google.com/api"}), %{
               "url" => "google|microsoft"
             })
    end

    test "matches second term" do
      assert passes?(make_exchange(%{url: "https://microsoft.com/api"}), %{
               "url" => "google|microsoft"
             })
    end

    test "rejects when neither term matches" do
      refute passes?(make_exchange(%{url: "https://other.com"}), %{"url" => "google|microsoft"})
    end
  end

  describe "protocol filter (upstream_protocol)" do
    test "matches upstream_protocol field" do
      assert passes?(make_exchange(%{upstream_protocol: "HTTP/2"}), %{"protocol" => "http/2"})
    end

    test "rejects non-matching protocol" do
      refute passes?(make_exchange(%{upstream_protocol: "HTTP/1.1"}), %{"protocol" => "http/2"})
    end

    test "handles nil upstream_protocol" do
      refute passes?(make_exchange(%{upstream_protocol: nil}), %{"protocol" => "http/2"})
    end
  end

  describe "client_protocol filter" do
    test "matches client_protocol field" do
      assert passes?(
               make_exchange(%{client_protocol: "HTTP/1.1"}),
               %{"client_protocol" => "http/1.1"}
             )
    end

    test "rejects non-matching client protocol" do
      refute passes?(make_exchange(%{client_protocol: "HTTP/2"}), %{
               "client_protocol" => "http/1.1"
             })
    end
  end

  describe "direction filter (feature 026: reverse-proxy support)" do
    test "empty filter passes forward exchanges" do
      assert passes?(make_exchange(%{direction: :forward}), %{"direction" => ""})
    end

    test "empty filter passes reverse exchanges" do
      assert passes?(make_exchange(%{direction: :reverse}), %{"direction" => ""})
    end

    test "forward filter matches forward exchanges" do
      assert passes?(make_exchange(%{direction: :forward}), %{"direction" => "forward"})
    end

    test "forward filter rejects reverse exchanges" do
      refute passes?(make_exchange(%{direction: :reverse}), %{"direction" => "forward"})
    end

    test "reverse filter matches reverse exchanges" do
      assert passes?(make_exchange(%{direction: :reverse}), %{"direction" => "reverse"})
    end

    test "reverse filter rejects forward exchanges" do
      refute passes?(make_exchange(%{direction: :forward}), %{"direction" => "reverse"})
    end

    test "exchanges without a direction key count as forward (streamed pending rows)" do
      assert passes?(make_exchange(), %{"direction" => "forward"})
      refute passes?(make_exchange(), %{"direction" => "reverse"})
    end

    test "nil direction counts as forward" do
      assert passes?(make_exchange(%{direction: nil}), %{"direction" => "forward"})
      refute passes?(make_exchange(%{direction: nil}), %{"direction" => "reverse"})
    end

    test "string direction from broadcasts is tolerated" do
      assert passes?(make_exchange(%{direction: "reverse"}), %{"direction" => "reverse"})
      refute passes?(make_exchange(%{direction: "reverse"}), %{"direction" => "forward"})
    end
  end

  describe "response_time filter" do
    test "matches when response_time_us is within range" do
      # Filter values are in ms, response_time_us is in µs
      assert passes?(make_exchange(%{response_time_us: 100_000}), %{
               "response_time_min" => "50",
               "response_time_max" => "200"
             })
    end

    test "rejects when response_time_us is below min" do
      refute passes?(make_exchange(%{response_time_us: 10_000}), %{"response_time_min" => "50"})
    end

    test "rejects when response_time_us is above max" do
      refute passes?(make_exchange(%{response_time_us: 300_000}), %{"response_time_max" => "200"})
    end

    test "passes when response_time_us is nil (pending request)" do
      assert passes?(make_exchange(%{response_time_us: nil}), %{"response_time_min" => "50"})
    end
  end

  describe "body filter" do
    test "matches request body preview" do
      assert passes?(
               make_exchange(%{request_body_preview: ~s({"user": "alice"})}),
               %{"body" => "alice"}
             )
    end

    test "matches response body preview" do
      assert passes?(
               make_exchange(%{response_body_preview: ~s({"result": "success"})}),
               %{"body" => "success"}
             )
    end

    test "matches case-insensitively" do
      assert passes?(
               make_exchange(%{request_body_preview: "Hello World"}),
               %{"body" => "hello"}
             )
    end

    test "rejects when neither body matches" do
      refute passes?(
               make_exchange(%{
                 request_body_preview: "something else",
                 response_body_preview: "other content"
               }),
               %{"body" => "notfound"}
             )
    end

    test "rejects when both bodies are nil" do
      refute passes?(
               make_exchange(%{request_body_preview: nil, response_body_preview: nil}),
               %{"body" => "search"}
             )
    end
  end

  describe "headers filter" do
    test "matches request headers" do
      assert passes?(
               make_exchange(%{request_headers: %{"authorization" => "Bearer token123"}}),
               %{"headers" => "bearer"}
             )
    end

    test "matches response headers" do
      assert passes?(
               make_exchange(%{response_headers: %{"x-custom" => "my-value"}}),
               %{"headers" => "my-value"}
             )
    end

    test "rejects when no header matches" do
      refute passes?(make_exchange(), %{"headers" => "nonexistent"})
    end
  end

  describe "query_params filter" do
    test "matches query param value" do
      assert passes?(make_exchange(%{query_params: %{"search" => "elixir"}}), %{
               "query_params" => "elixir"
             })
    end

    test "rejects when no param matches" do
      refute passes?(make_exchange(%{query_params: %{"page" => "1"}}), %{
               "query_params" => "elixir"
             })
    end
  end

  describe "request_body_size filter" do
    test "matches with >= operator" do
      assert passes?(make_exchange(%{request_body_size: 2048}), %{
               "request_body_size" => ">=1KB"
             })
    end

    test "rejects when size is below threshold" do
      refute passes?(make_exchange(%{request_body_size: 500}), %{
               "request_body_size" => ">=1KB"
             })
    end

    test "matches with < operator" do
      assert passes?(make_exchange(%{request_body_size: 500}), %{
               "request_body_size" => "<1KB"
             })
    end

    test "matches with = operator" do
      assert passes?(make_exchange(%{request_body_size: 1024}), %{
               "request_body_size" => "=1KB"
             })
    end
  end

  describe "response_body_size filter" do
    test "matches with > operator" do
      assert passes?(make_exchange(%{response_body_size: 2_000_000}), %{
               "response_body_size" => ">1MB"
             })
    end

    test "rejects when size is below threshold" do
      refute passes?(make_exchange(%{response_body_size: 500}), %{
               "response_body_size" => ">1MB"
             })
    end
  end

  describe "body filter with OR" do
    test "matches first OR term" do
      assert passes?(
               make_exchange(%{request_body_preview: ~s({"status": "error"})}),
               %{"body" => "error|success"}
             )
    end

    test "matches second OR term" do
      assert passes?(
               make_exchange(%{response_body_preview: "operation success"}),
               %{"body" => "error|success"}
             )
    end

    test "rejects when neither term matches" do
      refute passes?(
               make_exchange(%{
                 request_body_preview: "pending",
                 response_body_preview: "waiting"
               }),
               %{"body" => "error|success"}
             )
    end
  end

  describe "request_body_size filter with AND range" do
    test "matches value within range" do
      assert passes?(make_exchange(%{request_body_size: 512_000}), %{
               "request_body_size" => ">100KB&<1MB"
             })
    end

    test "rejects value below range" do
      refute passes?(make_exchange(%{request_body_size: 50_000}), %{
               "request_body_size" => ">100KB&<1MB"
             })
    end

    test "rejects value above range" do
      refute passes?(make_exchange(%{request_body_size: 2_000_000}), %{
               "request_body_size" => ">100KB&<1MB"
             })
    end
  end

  describe "combined filters" do
    test "all filters must pass" do
      exchange =
        make_exchange(%{
          method: "POST",
          url: "https://api.example.com/users",
          status_code: 201,
          response_time_us: 150,
          upstream_protocol: "HTTP/2",
          request_body_preview: ~s({"name": "alice"}),
          request_body_size: 2048
        })

      assert passes?(exchange, %{
               "methods" => ["POST"],
               "url" => "example",
               "status" => "201",
               "response_time_max" => "200",
               "body" => "alice",
               "request_body_size" => ">=1KB"
             })
    end

    test "fails if any filter rejects" do
      exchange =
        make_exchange(%{
          method: "POST",
          url: "https://api.example.com/users",
          status_code: 201,
          response_time_us: 150
        })

      # Method doesn't match
      refute passes?(exchange, %{
               "methods" => ["GET"],
               "url" => "example",
               "status" => "201"
             })
    end
  end
end
