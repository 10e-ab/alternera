defmodule Alternera.Proxy.ReverseHeadersTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.ReverseHeaders
  alias Alternera.Proxy.TraceContext

  describe "traceparent/2" do
    test "an exchange that is its own trace names its id as trace and parent, sampled" do
      id = Uniq.UUID.uuid7()
      hex = TraceContext.to_hex(id)

      assert {:ok, value} = ReverseHeaders.traceparent(nil, id)
      assert value == "00-" <> hex <> "-" <> binary_part(hex, 16, 16) <> "-01"

      assert {:ok, %{trace_id: ^id, flags: 1}} =
               TraceContext.parse_traceparent([{"traceparent", value}])
    end

    test "an exchange in another trace names that trace and its own id as parent" do
      trace = Uniq.UUID.uuid7()
      id = Uniq.UUID.uuid7()

      assert {:ok, "00-" <> rest} = ReverseHeaders.traceparent(trace, id)

      assert rest ==
               TraceContext.to_hex(trace) <>
                 "-" <> binary_part(TraceContext.to_hex(id), 16, 16) <> "-01"
    end

    test "an id whose right-most 8 bytes are zero gives none" do
      assert ReverseHeaders.traceparent(nil, "01234567-89ab-cdef-0000-000000000000") == :error
    end
  end

  test "request_start/1 is t= and microseconds since the epoch" do
    at = ~U[2026-10-29 12:00:00.123456Z]
    assert ReverseHeaders.request_start(at) == "t=1793275200123456"
  end

  describe "server_timing?/2" do
    test "a Configuration step's directive decides over the site's flag, either way" do
      assert ReverseHeaders.server_timing?(%{send_server_timing: true}, %{})
      refute ReverseHeaders.server_timing?(%{send_server_timing: false}, %{})

      assert ReverseHeaders.server_timing?(%{send_server_timing: false}, %{
               send_server_timing: true
             })

      refute ReverseHeaders.server_timing?(%{send_server_timing: true}, %{
               send_server_timing: false
             })
    end

    test "the forward path never sends it" do
      refute ReverseHeaders.server_timing?(nil, %{})
      refute ReverseHeaders.server_timing?(nil, %{send_server_timing: true})
    end
  end

  describe "server_timing/1" do
    test "writes each known duration in milliseconds with three decimals" do
      assert ReverseHeaders.server_timing(%{
               total_us: 12_345,
               pipeline_us: 7,
               upstream_us: 10_000
             }) ==
               "alternera-total;dur=12.345, alternera-pipeline;dur=0.007, alternera-upstream;dur=10.000"
    end

    test "leaves out what is unknown or negative, and is nil when nothing is left" do
      assert ReverseHeaders.server_timing(%{total_us: 1_500, pipeline_us: nil, upstream_us: -1}) ==
               "alternera-total;dur=1.500"

      assert ReverseHeaders.server_timing(%{}) == nil
    end
  end

  describe "forwarded_twin?/1" do
    test "a forwarded header spelled with `_` or `.` for `-`, in any case" do
      for name <- ~w(X_Forwarded_For x_forwarded_for X-Forwarded_For X.Forwarded.Proto
                     x_forwarded_host X_Real_IP x.real-ip) do
        assert ReverseHeaders.forwarded_twin?(name), name
      end
    end

    test "not the names themselves, nor any other header" do
      for name <- ~w(X-Forwarded-For x-real-ip Forwarded X_Forwarded_Port X_Forwarded_Fo
                     X_Client_IP Content_Length x_kept_header_x) do
        refute ReverseHeaders.forwarded_twin?(name), name
      end
    end
  end

  describe "client_forwarding?/1" do
    test "the rest of the forwarded family, with `_` or `.` for `-` too" do
      for name <- ~w(x-forwarded-port x-forwarded-prefix x-forwarded-scheme x-forwarded-ssl
                     x-forwarded-server x_forwarded_prefix x.forwarded.port x_forwarded_for
                     x-original-url x_original_url x-rewrite-url x.rewrite.url x-original-host) do
        assert ReverseHeaders.client_forwarding?(name), name
      end
    end

    test "not the three the proxy states, nor another header" do
      for name <- ~w(x-forwarded-for x-forwarded-proto x-forwarded-host forwarded x-real-ip
                     x-forwardedfor x-original-urls x-rewrite x-original x-client-ip
                     ax-forwarded-port) do
        refute ReverseHeaders.client_forwarding?(name), name
      end
    end

    test "drop_client_forwarding/1 says when it left the list as it was" do
      kept = [{"host", "a"}, {"x-forwarded-for", "1.1.1.1"}, {"accept", "*/*"}]
      assert ReverseHeaders.drop_client_forwarding(kept) == :unchanged

      assert ReverseHeaders.drop_client_forwarding(
               kept ++ [{"x-forwarded-prefix", "//evil"}, {"x_original_url", "/admin"}]
             ) == {:ok, kept}
    end
  end

  describe "log_dropped_forwarding/2" do
    test "names the headers, the site and the client, and no value" do
      Alternera.LogLevelHelpers.raise_module_level(ReverseHeaders, :info)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          ReverseHeaders.log_dropped_forwarding(
            [{"host", "a"}, {"x-original-url", "/admin"}, {"x-forwarded-prefix", "/p"}],
            %{site_id: "site-1", client_ip: "203.0.113.9"}
          )
        end)

      assert log =~ "x-original-url, x-forwarded-prefix"
      assert log =~ "site-1"
      assert log =~ "203.0.113.9"
      refute log =~ "/admin"
    end
  end

  describe "shadowing_twins/1" do
    test "a twin of a header that is in the list" do
      headers = [
        {"x-authenticated-client", "client-7"},
        {"x_authenticated_client", "forged"},
        {"x.authenticated.client", "forged"},
        {"x_kept", "1"}
      ]

      assert ReverseHeaders.shadowing_twins(headers) ==
               ["x_authenticated_client", "x.authenticated.client"]
    end

    test "a twin of a framing field, whether or not the field is there" do
      assert ReverseHeaders.shadowing_twins([{"host", "a"}, {"content_length", "40"}]) ==
               ["content_length"]

      assert ReverseHeaders.shadowing_twins([{"transfer.encoding", "chunked"}]) ==
               ["transfer.encoding"]
    end

    test "nothing for a twin that shadows no header, or a list with none" do
      assert ReverseHeaders.shadowing_twins([{"x_kept", "1"}, {"x-other", "2"}]) == []
      assert ReverseHeaders.shadowing_twins([{"host", "a"}, {"accept", "*/*"}]) == []
    end
  end
end
