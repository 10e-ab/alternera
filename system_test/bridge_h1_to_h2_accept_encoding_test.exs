# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.BridgeH1ToH2AcceptEncodingTest do
  @moduledoc """
  Byte-faithful `Accept-Encoding` handling on the H1→H2 bridge.

  The bridge used to STRIP the client's `Accept-Encoding` in
  `HeaderTranslator.h1_to_h2/3` to coerce an uncompressed upstream body for
  inspection/recording. That was a transparency violation (it rewrote the
  client↔upstream content-coding negotiation) and it was redundant: the
  forwarding path is already verbatim, and both inspection (`InspectionBuffer`)
  and recording (`Recording.needs_recorder_pipeline?` →
  `BodyStorage.decompress_response_body`) decompress their own copies. The strip
  was removed so the bridge forwards `Accept-Encoding` untouched.

  This file pins the corrected behavior end to end:

    1. A client-supplied `Accept-Encoding` reaches the H2 upstream verbatim
       (regression lock — it used to be stripped).
    2. A compressed upstream response (`Content-Encoding: gzip`) is forwarded to
       the H1 client byte-for-byte with the header intact.
    3. The recorded exchange stores the DECOMPRESSED plaintext body — i.e. the
       proxy forwards untouched but decompresses to record.
    4. When the client sends NO `Accept-Encoding`, the bridge does NOT synthesize
       one (byte-faithful — guards against re-introducing the strip as an
       `identity` injection).

  Setup mirrors `bridge_h1_to_h2_body_recording_test.exs`: H1 inbound client →
  tenant `outbound_protocol_preference: :http2` → h2c-only Bandit upstream so the
  H1→H2 bridge actually engages.
  """

  use ExUnit.Case, async: false

  require Logger

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test
  @moduletag :streaming
  @moduletag :bridge_h1_to_h2_accept_encoding

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on PROXY_PORT")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    end)

    {:ok, tenant: tenant}
  end

  setup ctx do
    # h2c-only Bandit upstream so the H1→H2 bridge engages (an H1-capable
    # upstream would let the H1 pool path serve it instead).
    TestServer.start(
      scheme: :http,
      http_server: {
        TestServer.HTTPServer.Bandit,
        [
          http_1_options: [enabled: false],
          http_2_options: [enabled: true]
        ]
      }
    )

    Process.sleep(100)
    {:ok, ctx}
  end

  describe "Accept-Encoding is forwarded verbatim across the H1→H2 bridge" do
    test "client AE reaches upstream; gzip body forwarded verbatim; recorded decompressed",
         %{tenant: tenant} do
      # Large + highly compressible so the gzip body is genuinely smaller than
      # the plaintext (tiny strings gzip LARGER due to ~18 bytes of framing).
      plaintext =
        ~s({"message":"byte-faithful-bridge-gzip","items":[) <>
          (1..200 |> Enum.map_join(",", fn i -> ~s({"id":#{i},"v":"repeat-repeat"}) end)) <>
          "]}"

      gz = :zlib.gzip(plaintext)
      assert byte_size(gz) < byte_size(plaintext), "fixture must actually compress smaller"

      TestServer.add("/bridge-ae-gzip",
        via: :get,
        to: fn conn ->
          # Echo what Accept-Encoding the upstream actually received, and reply
          # with a pre-gzipped body + Content-Encoding: gzip.
          ae = conn |> Plug.Conn.get_req_header("accept-encoding") |> List.first() || "<none>"

          conn
          |> Plug.Conn.put_resp_header("content-encoding", "gzip")
          |> Plug.Conn.put_resp_header("x-upstream-accept-encoding", ae)
          |> Plug.Conn.send_resp(200, gz)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/bridge-ae-gzip"),
          headers: [{"accept-encoding", "gzip"}]
        )

      assert response.status == 200

      # (1) Regression lock: the client's Accept-Encoding reached the H2 upstream
      #     (the bridge used to strip it).
      assert header_value(response.headers, "x-upstream-accept-encoding") == "gzip",
             "bridge must forward Accept-Encoding to the H2 upstream verbatim"

      # (2) Byte-faithful: client receives the gzip body byte-for-byte with the
      #     Content-Encoding header intact (no decompression on the wire).
      assert header_value(response.headers, "content-encoding") == "gzip",
             "Content-Encoding: gzip must be preserved end-to-end"

      assert response.body == gz,
             "compressed response body must be forwarded byte-for-byte"

      # (3) Decompress-to-record: the recorded exchange stores plaintext.
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.upstream_protocol == "HTTP/2"

      assert exchange.response_text_body == plaintext,
             "recorded body must be the DECOMPRESSED plaintext (decompress-to-record), got: " <>
               inspect(exchange.response_text_body)
    end

    test "no Accept-Encoding is synthesized when the client omits it", %{tenant: _tenant} do
      TestServer.add("/bridge-ae-absent",
        via: :get,
        to: fn conn ->
          ae = conn |> Plug.Conn.get_req_header("accept-encoding") |> List.first() || "<none>"

          conn
          |> Plug.Conn.put_resp_header("x-upstream-accept-encoding", ae)
          |> Plug.Conn.send_resp(200, "ok")
        end
      )

      # No accept-encoding header on the request (the default test headers carry
      # none — verified against test_request_headers.ex).
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-ae-absent"))

      assert response.status == 200

      assert header_value(response.headers, "x-upstream-accept-encoding") == "<none>",
             "bridge must NOT synthesize an Accept-Encoding the client didn't send " <>
               "(byte-faithful — no `identity` injection)"
    end
  end

  # Case-insensitive single-value lookup over a Mint-style header list.
  defp header_value(headers, name) do
    target = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == target, do: v
    end)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
