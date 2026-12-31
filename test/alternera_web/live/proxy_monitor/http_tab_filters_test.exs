defmodule AlterneraWeb.ProxyMonitor.HttpTabFiltersTest do
  use ExUnit.Case, async: true

  alias AlterneraWeb.ProxyMonitor.HttpTab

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

  # `window` is the {from_id, to_id} UUIDv7 pair the reload query bounds on;
  # nil means unbounded, which is what these filter-by-filter tests want.
  defp passes?(exchange, filters, window \\ nil) do
    merged = Map.merge(@empty_filters, filters)
    filters_lc = HttpTab.precompute_lowercase_filters(merged)
    HttpTab.exchange_passes_filters?(exchange, merged, filters_lc, window)
  end

  describe "no filters" do
    test "exchange passes with empty filters" do
      assert passes?(make_exchange(), %{})
    end
  end

  # A header or a query value is whatever bytes the client sent, and a row
  # that raised here took the whole view down with it.
  test "a value that is not UTF-8 is matched like another" do
    row =
      make_exchange(%{
        request_headers: %{"x-name" => <<0xFF, "ann">>},
        query_params: %{"q" => <<0xFF, "bob">>}
      })

    assert passes?(row, %{"headers" => "x-name"})
    refute passes?(row, %{"headers" => "x-other"})
    assert passes?(row, %{"query_params" => "q"})
    refute passes?(row, %{"query_params" => "zz"})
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

  # Both protocol selects send a GROUP, not the wire version stored on the
  # row: "http1", "http2" or "none". These tests used to pass "http/2" and
  # "http/1.1", values the UI cannot produce, so they went green while the
  # predicate matched nothing for every value a user could actually pick.
  describe "protocol filter (upstream_protocol)" do
    test "http2 matches an HTTP/2 upstream" do
      assert passes?(make_exchange(%{upstream_protocol: "HTTP/2"}), %{"protocol" => "http2"})
    end

    test "http2 rejects an HTTP/1.1 upstream" do
      refute passes?(make_exchange(%{upstream_protocol: "HTTP/1.1"}), %{"protocol" => "http2"})
    end

    test "http1 covers both HTTP/1.0 and HTTP/1.1" do
      assert passes?(make_exchange(%{upstream_protocol: "HTTP/1.0"}), %{"protocol" => "http1"})
      assert passes?(make_exchange(%{upstream_protocol: "HTTP/1.1"}), %{"protocol" => "http1"})
    end

    test "none matches only a missing upstream protocol" do
      assert passes?(make_exchange(%{upstream_protocol: nil}), %{"protocol" => "none"})
      assert passes?(make_exchange(%{upstream_protocol: ""}), %{"protocol" => "none"})
      refute passes?(make_exchange(%{upstream_protocol: "HTTP/2"}), %{"protocol" => "none"})
    end

    test "handles nil upstream_protocol" do
      refute passes?(make_exchange(%{upstream_protocol: nil}), %{"protocol" => "http2"})
    end
  end

  describe "client_protocol filter" do
    test "http1 matches an HTTP/1.1 client" do
      assert passes?(
               make_exchange(%{client_protocol: "HTTP/1.1"}),
               %{"client_protocol" => "http1"}
             )
    end

    test "rejects non-matching client protocol" do
      refute passes?(make_exchange(%{client_protocol: "HTTP/2"}), %{
               "client_protocol" => "http1"
             })
    end

    # Wider than the upstream clause on purpose: it mirrors
    # `QueryBuilder.apply_client_protocol_filter/2`, which accepts both.
    test "http2 covers HTTP/2.0 as well as HTTP/2" do
      assert passes?(make_exchange(%{client_protocol: "HTTP/2"}), %{"client_protocol" => "http2"})

      assert passes?(
               make_exchange(%{client_protocol: "HTTP/2.0"}),
               %{"client_protocol" => "http2"}
             )
    end
  end

  describe "id filter" do
    # `QueryBuilder.apply_id_filter/2` takes one full uuid, the rule the
    # panel validates: a fragment or a `|` list matches no row.
    test "matches the full id in either case" do
      exchange = make_exchange(%{id: "01a0be53-59cb-7f36-8459-f00205aba1b1"})

      assert passes?(exchange, %{"id" => "01a0be53-59cb-7f36-8459-f00205aba1b1"})
      assert passes?(exchange, %{"id" => "01A0BE53-59CB-7F36-8459-F00205ABA1B1"})
      refute passes?(exchange, %{"id" => " 01a0be53-59cb-7f36-8459-f00205aba1b1 "})
      refute passes?(exchange, %{"id" => "01a0be53-59cb-7f36-8459-f00205aba1b2"})
    end

    test "a fragment or an OR list matches nothing" do
      exchange = make_exchange(%{id: "01a0be53-59cb-7f36-8459-f00205aba1b1"})

      refute passes?(exchange, %{"id" => "01a0be53"})
      refute passes?(exchange, %{"id" => "7f36"})

      refute passes?(exchange, %{
               "id" => "01a0be53-59cb-7f36-8459-f00205aba1b1|01a0be53-59cb-7f36-8459-f00205aba1b2"
             })
    end
  end

  describe "connection_id filter" do
    @inbound "019ff1b3-d09b-791e-86d1-4f9145fd58b5"
    @outbound "019ff1b3-d09b-791e-86d1-4f9145fd58b6"

    test "matches either the inbound or the outbound connection" do
      exchange =
        make_exchange(%{inbound_connection_id: @inbound, outbound_connection_id: @outbound})

      assert passes?(exchange, %{"connection_id" => @inbound})
      assert passes?(exchange, %{"connection_id" => @outbound})
      refute passes?(exchange, %{"connection_id" => "019ff1b3-d09b-791e-86d1-4f9145fd58b7"})
    end

    test "a row with no connection ids never matches" do
      exchange = make_exchange(%{inbound_connection_id: nil, outbound_connection_id: nil})

      refute passes?(exchange, %{"connection_id" => @inbound})
    end

    # `QueryBuilder.apply_connection_id_filter/2` matches no row for a value
    # that is not one full uuid, so the predicate refuses the row too — even
    # when the value is a fragment of its id.
    test "a value that is not one full uuid matches nothing" do
      exchange = make_exchange(%{inbound_connection_id: @inbound})

      refute passes?(exchange, %{"connection_id" => "not-a-uuid"})
      refute passes?(exchange, %{"connection_id" => String.slice(@inbound, 0, 8)})
    end

    test "surrounding whitespace is refused, as the validator refuses it" do
      exchange = make_exchange(%{inbound_connection_id: @inbound})

      refute passes?(exchange, %{"connection_id" => "  #{@inbound} "})
    end
  end

  describe "date window" do
    @id "01a0be53-59cb-7f36-8459-f00205aba1b1"

    test "nil window admits everything" do
      assert passes?(make_exchange(%{id: @id}), %{}, nil)
    end

    test "a row above the upper bound is excluded" do
      refute passes?(
               make_exchange(%{id: @id}),
               %{},
               {nil, "01a0be53-0000-7000-8000-000000000000"}
             )
    end

    test "a row below the lower bound is excluded" do
      refute passes?(
               make_exchange(%{id: @id}),
               %{},
               {"01a0be54-0000-7000-8000-000000000000", nil}
             )
    end

    test "a row inside both bounds is admitted" do
      window = {"01a0be53-0000-7000-8000-000000000000", "01a0be54-0000-7000-8000-000000000000"}

      assert passes?(make_exchange(%{id: @id}), %{}, window)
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

    # What a reverse site dropped from the request was the client's too.
    test "matches the headers a reverse site dropped" do
      exchange = make_exchange(%{dropped_request_headers: %{"x-original-url" => "/admin"}})

      assert passes?(exchange, %{"headers" => "X-Original-URL"})
      assert passes?(exchange, %{"headers" => "/admin"})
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
