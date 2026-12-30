defmodule Alternera.Proxy.ConnectionRecorderBroadcastTest do
  @moduledoc """
  The connections tab filters a live row against the same string values its
  select offers, because the row it lists comes back from a text column.
  `connection_type` and `pool_type` are Ash `:atom` attributes and every
  caller passes an atom, so the recorder stringifies them — for the stored
  row it always did, for the broadcast it did not, and a live connection
  could therefore never match the Type or Pool Type filter. It showed up
  only on the next reload.

  This asserts on what the recorder actually puts on the stream, which the
  tab's oracle property cannot: that test pushes a payload the fixtures
  build, so it would not notice the recorder itself regressing.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp subscribe(stream) do
    StreamBuffer.subscribe([stream], self(), active_tab: "connections", paused: false)
    stream
  end

  test "an inbound open broadcasts connection_type as a string", %{tenant: tenant} do
    stream = subscribe(StreamTypes.inbound_connections(tenant.id))

    ConnectionRecorder.record_inbound_open(%{
      connection_id: "1",
      connection_type: :https,
      client_ip: "127.0.0.1",
      client_port: 54_321,
      target_host: "api.example.test",
      target_port: 443,
      tenant_id: tenant.id
    })

    assert_receive {:stream_batch, ^stream, %{messages: messages}}, 5_000
    assert [{:inbound_open, payload}] = messages

    assert payload.connection_type == "https",
           "expected a string, got #{inspect(payload.connection_type)} — " <>
             "the Type filter compares against the select's string value"
  end

  # A NUL or a byte that is not UTF-8 broke an open tab.
  test "handshake bytes a peer chose are broadcast as text", %{tenant: tenant} do
    stream = subscribe(StreamTypes.inbound_connections(tenant.id))

    ConnectionRecorder.record_inbound_open(%{
      connection_id: "1",
      connection_type: :passthrough,
      client_ip: "127.0.0.1",
      client_port: 54_321,
      target_host: "api.example.test",
      target_port: 443,
      sni_hostname: "a" <> <<0>> <> ".example.test",
      alpn_protocol: <<0xFF>>,
      server_cert_subject: String.duplicate("x", 5_000),
      tenant_id: tenant.id
    })

    assert_receive {:stream_batch, ^stream, %{messages: [{:inbound_open, payload}]}}, 5_000
    assert payload.sni_hostname == "a\\x00.example.test"
    assert payload.alpn_protocol == "\\xFF"
    assert String.length(payload.server_cert_subject) == 1_000
    assert {:ok, _json} = Jason.encode(Map.take(payload, [:sni_hostname, :alpn_protocol]))
  end

  test "an outbound open broadcasts pool_type and connection_type as strings", %{tenant: tenant} do
    stream = subscribe(StreamTypes.outbound_connections(tenant.id))

    ConnectionRecorder.record_outbound_open(%{
      pool_type: :http1,
      host: "api.example.test",
      port: 443,
      connection_type: :https,
      tenant_id: tenant.id
    })

    assert_receive {:stream_batch, ^stream, %{messages: messages}}, 5_000
    assert [{:outbound_open, payload}] = messages

    assert payload.pool_type == "http1"
    assert payload.connection_type == "https"
  end
end
