defmodule ReactiveProxy.Proxy.HttpProxyServerPathDispatchTest do
  @moduledoc """
  Tests for the path-selection wiring in `HttpProxyServer` per task T026.

  Asserts that `PathSelector.select/3` is called at the protocol-detection
  branch point and that the right downstream handler is invoked.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.PathSelector

  @telemetry_event [:reactive_proxy, :path_selector, :decision]

  setup do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      @telemetry_event,
      fn event, measurements, metadata, _ ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "PathSelector dispatch decisions" do
    test "HTTP/1.1 plain selects streaming forward" do
      assert {:streaming_forward, :h1} = PathSelector.select(:http1, nil, [])
    end

    test "HTTP/1 with h2c upgrade selects :parse_reserialize" do
      assert PathSelector.select(:http1_h2c_upgrade, nil, []) == :parse_reserialize
    end

    test "HTTP/2 prior knowledge selects streaming forward (streaming holder)" do
      # Post-T076 all H2 inbound routes through the streaming H2 holder
      # (`decide/1` rule 3: only :h2c_upgrade defers to legacy). So
      # prior-knowledge H2 is a streaming decision, not :parse_reserialize.
      assert {:streaming_forward, :h2_cleartext} =
               PathSelector.select(:http2_prior_knowledge, nil, [])
    end
  end

  describe "HttpProxyServer wiring" do
    @tag :integration
    test "streaming decision is emitted by PathSelector for plain HTTP/1.1" do
      # Post-T107 every H1 decision is served by the H1 streaming pool path
      # (`H1PoolForwarder`); this asserts only the PathSelector decision label
      # via the telemetry event. End-to-end wiring is covered by system tests.
      PathSelector.select(:http1, nil, [])
      assert_receive {:telemetry, @telemetry_event, _, %{decision: :streaming}}
    end

    @tag :integration
    test "legacy decision is emitted for the one remaining deferral (h2c upgrade)" do
      # Post-T076 every real protocol maps to streaming — `:http2` is not a
      # legacy protocol label at all (it hits the unknown-protocol default
      # and correctly selects streaming). The only decision that still
      # defers to parse-reserialize is the h2c UPGRADE, so that is what the
      # legacy telemetry label is asserted on.
      assert PathSelector.select(:http1_h2c_upgrade, nil, []) == :parse_reserialize
      assert_receive {:telemetry, @telemetry_event, _, %{decision: :legacy}}
    end
  end

  describe "connect_bound_initial_data?/1 — fragmented CONNECT routing (W8.12)" do
    alias ReactiveProxy.Proxy.HttpProxyServer

    test "complete CONNECT head routes to the parse front door" do
      assert HttpProxyServer.connect_bound_initial_data?("CONNECT example.com:443 HTTP/1.1\r\n")
    end

    test "fragments that are prefixes of \"CONNECT \" also route there" do
      # Pre-fix only the full "CONNECT " prefix matched; a first segment of
      # "CONN" fell through to the streaming H1 codec, which then parsed the
      # completed CONNECT as a regular request (mis-tunneled MITM traffic).
      for frag <- ["C", "CO", "CON", "CONN", "CONNE", "CONNEC", "CONNECT"] do
        assert HttpProxyServer.connect_bound_initial_data?(frag),
               "expected #{inspect(frag)} to be CONNECT-bound"
      end
    end

    test "non-CONNECT data does not" do
      refute HttpProxyServer.connect_bound_initial_data?("GET / HTTP/1.1\r\n")
      refute HttpProxyServer.connect_bound_initial_data?("G")
      refute HttpProxyServer.connect_bound_initial_data?("CONNECTX / HTTP/1.1\r\n")
      refute HttpProxyServer.connect_bound_initial_data?("")
    end
  end

  describe "peek_request_headers/1 — gap #3 (header-authed dispatch)" do
    alias ReactiveProxy.Proxy.HttpProxyServer

    test "extracts headers from a complete request head" do
      data =
        "GET / HTTP/1.1\r\n" <>
          "Host: x.example\r\n" <>
          "Proxy-Authorization: Basic Zm9vOmJhcg==\r\n" <>
          "User-Agent: curl\r\n\r\n"

      assert {:ok, headers} = HttpProxyServer.peek_request_headers(data)
      assert Map.get(headers, "proxy-authorization") == "Basic Zm9vOmJhcg=="
      assert Map.get(headers, "host") == "x.example"
    end

    test "downcases keys so basic-auth lookup is case-agnostic" do
      data = "GET / HTTP/1.1\r\nHost: x\r\nPROXY-AUTHORIZATION: Bearer t\r\n\r\n"
      assert {:ok, headers} = HttpProxyServer.peek_request_headers(data)
      assert Map.get(headers, "proxy-authorization") == "Bearer t"
    end

    test "returns :incomplete when head boundary is not present" do
      assert :incomplete = HttpProxyServer.peek_request_headers("GET / HTTP/1.1\r\nHost: x\r\n")
    end

    test "a version-less request line is refused, not awaited" do
      assert {:error, :malformed_head} = HttpProxyServer.peek_request_headers("GET /x\r\n")
    end

    test "an LF-only head is refused rather than held to the head deadline" do
      # This stack terminates heads on CRLFCRLF only, so no number of extra
      # bytes can ever make an LF-only head parse. Answering it fast is the
      # whole point of the malformed-head classification.
      assert {:error, :malformed_head} =
               HttpProxyServer.peek_request_headers("GET /x HTTP/1.1\nHost: a\n\n")
    end

    test "colon-less padding cannot dodge the header-count limit" do
      # The lenient parse DROPS colon-less lines, so counting surviving
      # pairs let a head-bomb pad itself under the limit for free.
      padding = String.duplicate("junk-line-without-a-colon\r\n", 500)
      data = "GET / HTTP/1.1\r\nHost: x\r\n" <> padding <> "\r\n"

      assert {:error, :too_many_headers} = HttpProxyServer.peek_request_headers(data)
    end

    test "colon-less lines are still dropped from the parsed headers" do
      data = "GET / HTTP/1.1\r\nHost: x\r\ngarbage-line\r\nAccept: */*\r\n\r\n"

      assert {:ok, headers} = HttpProxyServer.peek_request_headers(data)
      assert Map.keys(headers) |> Enum.sort() == ["accept", "host"]
    end
  end
end
