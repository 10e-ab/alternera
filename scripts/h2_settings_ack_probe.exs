# Does the forward proxy port ACK a client's SETTINGS before any HEADERS?
# The raw-socket reproduction of finding F13 (docs/CONFORMANCE_FINDINGS.md),
# from the IP-authed System Test source 127.0.0.3:
#
#     elixir scripts/h2_settings_ack_probe.exs
#
# Healthy: [{4,0,0,12}, {8,0,0,4}, {4,1,0,0}] — SETTINGS, WINDOW_UPDATE, then
# SETTINGS+ACK. F13 was the same list without the last entry.
{:ok, s} = :gen_tcp.connect(~c"127.0.0.1", 8888, [:binary, active: false, ip: {127, 0, 0, 3}])
:ok = :gen_tcp.send(s, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" <> <<0::24, 4::8, 0::8, 0::32>>)

collect = fn collect, acc ->
  case :gen_tcp.recv(s, 0, 2_000) do
    {:ok, d} -> collect.(collect, acc <> d)
    {:error, r} -> {acc, r}
  end
end

{bytes, why} = collect.(collect, <<>>)

frames = fn
  frames, <<len::24, type::8, flags::8, _::1, sid::31, rest::binary>>
  when byte_size(rest) >= len ->
    <<_::binary-size(^len), more::binary>> = rest
    [{type, flags, sid, len} | frames.(frames, more)]

  _, _ ->
    []
end

IO.inspect(frames.(frames, bytes),
  label: "frames {type,flags,stream,len} (4=SETTINGS, flags 1=ACK)"
)

IO.puts("recv ended with #{inspect(why)}")
