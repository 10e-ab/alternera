# Raw HTTP/2 probe against the LIVE reverse TLS listener (:8443).
#
# Sends one request per probe with hand-built frames and prints every frame
# that comes back, with timing — the tool that triaged the h2spec reds into
# docs/CONFORMANCE_FINDINGS.md F16–F23 (h2spec's own report hides the error
# code of a RST_STREAM it did not expect: "got Timeout" can mean "got
# RST_STREAM with the wrong code, a millisecond later").
#
# Creates a throwaway certificate + reverse site for `localhost` in
# TEST_TENANT_ID (same fixtures the h2spec suite uses) and tears them down.
# Needs the dashboard on :4000 (`.system_test_api_key`) and the proxy
# running with ALTERNERA_REVERSE_PROXY_ENABLED=true. No docker.
#
#   TEST_TENANT_ID=<system-test-tenant-uuid> MIX_ENV=dev \
#     mix run --no-deps-check --no-start scripts/h2_live_probe.exs
#
# Edit the `probes` list at the bottom; each probe is
#   {name, headers_fun, extra_frames_fun}
# where `extra_frames_fun` receives `frame.(type, flags, sid, payload)` and
# returns bytes sent right after the HEADERS frame.

{:ok, _} = Application.ensure_all_started(:ssl)
{:ok, _} = Application.ensure_all_started(:req)
{:ok, _} = Application.ensure_all_started(:bandit)

alias AlterneraProxy.Conformance.{Fixtures, OkUpstream}

log = &IO.puts/1
key = File.read!(".system_test_api_key") |> String.trim()

api =
  Fixtures.new(
    api_base_url: System.get_env("API_BASE_URL", "http://127.0.0.1:4000"),
    api_key: key,
    tenant_id: System.fetch_env!("TEST_TENANT_ID"),
    tag: "h2probe"
  )

port = String.to_integer(System.get_env("CONFORMANCE_REVERSE_TLS_PORT", "8443"))
hostnames = ["localhost"]

frame_name = %{
  0 => :DATA,
  1 => :HEADERS,
  2 => :PRIORITY,
  3 => :RST_STREAM,
  4 => :SETTINGS,
  6 => :PING,
  7 => :GOAWAY,
  8 => :WINDOW_UPDATE,
  9 => :CONTINUATION
}

parse_frames = fn parse, bin ->
  case bin do
    <<len::24, type::8, flags::8, _::1, sid::31, rest::binary>> when byte_size(rest) >= len ->
      <<payload::binary-size(^len), tail::binary>> = rest
      [{type, flags, sid, payload} | parse.(parse, tail)]

    _ ->
      []
  end
end

describe = fn {ty, fl, sid, p} ->
  name = frame_name[ty] || ty

  extra =
    case {name, p} do
      {:RST_STREAM, <<c::32>>} -> " code=#{c}"
      {:GOAWAY, <<_::1, last::31, c::32, _::binary>>} -> " last=#{last} code=#{c}"
      _ -> ""
    end

  "#{name}(flags=#{fl} sid=#{sid} len=#{byte_size(p)}#{extra})"
end

probe = fn name, headers_fun, extra ->
  {:ok, sock} =
    :ssl.connect(
      ~c"127.0.0.1",
      port,
      [
        verify: :verify_none,
        alpn_advertised_protocols: ["h2"],
        server_name_indication: ~c"localhost",
        active: false,
        mode: :binary
      ],
      5000
    )

  t0 = System.monotonic_time(:millisecond)

  frame = fn type, flags, sid, payload ->
    <<byte_size(payload)::24, type::8, flags::8, 0::1, sid::31, payload::binary>>
  end

  :ok = :ssl.send(sock, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" <> frame.(4, 0, 0, <<>>))

  {block, _} =
    HPAX.encode(Enum.map(headers_fun.(), fn {k, v} -> {:no_store, k, v} end), HPAX.new(4096))

  :ok = :ssl.send(sock, frame.(1, 0x5, 1, IO.iodata_to_binary(block)) <> extra.(frame))

  recv = fn recv, acc, first_at ->
    case :ssl.recv(sock, 0, 3500) do
      {:ok, data} ->
        first_at = first_at || System.monotonic_time(:millisecond) - t0
        recv.(recv, acc <> data, first_at)

      {:error, r} ->
        {acc, r, first_at}
    end
  end

  {acc, reason, first_at} = recv.(recv, <<>>, nil)
  t = System.monotonic_time(:millisecond) - t0
  frames = parse_frames.(parse_frames, acc) |> Enum.map(describe)

  IO.puts(
    "#{name}: first bytes at #{inspect(first_at)}ms, recv ended at #{t}ms with " <>
      "#{inspect(reason)}\n    #{Enum.join(frames, " ")}"
  )

  :ssl.close(sock)
end

base = fn -> [{":method", "GET"}, {":scheme", "https"}, {":path", "/"}, {":authority", "localhost"}] end
none = fn _frame -> <<>> end

probes = [
  {"valid", base, none},
  {"missing :method (F16)", fn -> [{":scheme", "https"}, {":path", "/"}, {":authority", "localhost"}] end,
   none},
  {"empty :path (F16)",
   fn -> [{":method", "GET"}, {":scheme", "https"}, {":path", ""}, {":authority", "localhost"}] end, none},
  {"indexed static entry with empty value (F17) — needs a raw 0xba appended; literal form below",
   fn -> base.() ++ [{"user-agent", ""}] end, none},
  {"unknown pseudo (F22)", fn -> base.() ++ [{":foo", "bar"}] end, none},
  {"connection header (F22)", fn -> base.() ++ [{"connection", "keep-alive"}] end, none},
  {"DATA on idle stream 3 (F23)", base, fn frame -> frame.(0, 0x1, 3, "x") end},
  {"RST_STREAM on idle stream 3 (F23)", base, fn frame -> frame.(3, 0, 3, <<8::32>>) end},
  {"DATA after END_STREAM on stream 1 (F23)", base, fn frame -> frame.(0, 0x1, 1, "x") end},
  {"WINDOW_UPDATE increment 0 on stream 1 (F23)", base,
   fn frame -> frame.(8, 0, 1, <<0::32>>) end},
  {"PRIORITY on stream 0 (F20)", base, fn frame -> frame.(2, 0, 0, <<0::32, 16>>) end}
]

Fixtures.with_reverse_proxy_enabled(api, log, fn ->
  {:ok, upstream, upstream_port} = OkUpstream.start_link()

  try do
    Fixtures.with_certificate(api, log, hostnames, fn cert_id ->
      attrs = %{
        upstream_scheme: "http",
        upstream_host: "127.0.0.1",
        upstream_port: upstream_port,
        server_certificate_id: cert_id
      }

      Fixtures.with_site(api, log, hostnames, attrs, fn _site_id ->
        Process.sleep(300)
        Enum.each(probes, fn {name, headers, extra} -> probe.(name, headers, extra) end)
      end)
    end)
  after
    OkUpstream.stop(upstream)
  end
end)
