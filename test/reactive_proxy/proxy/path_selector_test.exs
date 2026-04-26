defmodule ReactiveProxy.Proxy.PathSelectorTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.PathSelector

  @telemetry_event [:reactive_proxy, :path_selector, :decision]

  setup do
    handler_id = {__MODULE__, make_ref()}
    test_pid = self()

    :telemetry.attach(
      handler_id,
      @telemetry_event,
      fn event, measurements, metadata, _config ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "applicable?/1" do
    test ":http1 and :http1_websocket_upgrade are applicable" do
      assert PathSelector.applicable?(:http1)
      assert PathSelector.applicable?(:http1_websocket_upgrade)
    end

    test "h2c upgrade, http2 variants, tls_alpn_h2, connect_tunnel are not applicable" do
      refute PathSelector.applicable?(:http1_h2c_upgrade)
      refute PathSelector.applicable?(:http2)
      refute PathSelector.applicable?(:http2_prior_knowledge)
      refute PathSelector.applicable?(:tls_alpn_h2)
      refute PathSelector.applicable?(:connect_tunnel)
    end
  end

  describe "select/3 — protocol mapping" do
    test ":http1 maps to :byte_faithful by default" do
      assert PathSelector.select(:http1, nil, []) == :byte_faithful
    end

    test ":http1_websocket_upgrade maps to :byte_faithful by default" do
      assert PathSelector.select(:http1_websocket_upgrade, nil, []) == :byte_faithful
    end

    test ":http1_h2c_upgrade maps to :parse_reserialize" do
      assert PathSelector.select(:http1_h2c_upgrade, nil, []) == :parse_reserialize
    end

    test ":http2 maps to :parse_reserialize" do
      assert PathSelector.select(:http2, nil, []) == :parse_reserialize
    end

    test ":http2_prior_knowledge maps to :parse_reserialize" do
      assert PathSelector.select(:http2_prior_knowledge, nil, []) == :parse_reserialize
    end

    test ":tls_alpn_h2 maps to :parse_reserialize" do
      assert PathSelector.select(:tls_alpn_h2, nil, []) == :parse_reserialize
    end

    test ":connect_tunnel maps to :parse_reserialize" do
      assert PathSelector.select(:connect_tunnel, nil, []) == :parse_reserialize
    end
  end

  describe "select/3 — tenant gating" do
    test "force_parse_reserialize: true forces :parse_reserialize for HTTP/1" do
      opts = [force_parse_reserialize: true]
      assert PathSelector.select(:http1, nil, opts) == :parse_reserialize
      assert PathSelector.select(:http1_websocket_upgrade, nil, opts) == :parse_reserialize
    end

    test "allowed_outbound_protocols missing :http1 forces :parse_reserialize for HTTP/1" do
      opts = [allowed_outbound_protocols: [:http2]]
      assert PathSelector.select(:http1, nil, opts) == :parse_reserialize
    end

    test "allowed_outbound_protocols including :http1 keeps :byte_faithful" do
      opts = [allowed_outbound_protocols: [:http1, :http2]]
      assert PathSelector.select(:http1, nil, opts) == :byte_faithful
    end

    test "allowed_outbound_protocols [:https1] alone keeps :byte_faithful for HTTP/1 (T053)" do
      # `:https1` is HTTP/1.1 over TLS — same application-layer protocol as
      # `:http1`, so an HTTP/1 inbound is forwardable byte-faithful even when
      # the tenant restricts outbound to HTTPS only. The Load Test tenant uses
      # `[:https1]` for its HTTPS scenarios; without this lift it would
      # silently fall back to parse-reserialize.
      opts = [allowed_outbound_protocols: [:https1]]
      assert PathSelector.select(:http1, nil, opts) == :byte_faithful
      assert PathSelector.select(:http1_websocket_upgrade, nil, opts) == :byte_faithful
    end

    test "allowed_outbound_protocols [:http1, :https1] keeps :byte_faithful (T053)" do
      opts = [allowed_outbound_protocols: [:http1, :https1]]
      assert PathSelector.select(:http1, nil, opts) == :byte_faithful
    end

    test "allowed_outbound_protocols [:http2] (no http1, no https1) forces :parse_reserialize (T053)" do
      opts = [allowed_outbound_protocols: [:http2]]
      assert PathSelector.select(:http1, nil, opts) == :parse_reserialize
    end
  end

  describe "select/3 — transport independence (T053)" do
    # The selector takes a detected protocol atom, not a socket. Once protocol
    # detection has classified the inbound traffic as `:http1`, the path
    # decision MUST be the same whether that detection came from a plaintext
    # `:gen_tcp` socket or from a `:ssl` socket inside a CONNECT-MITM tunnel.

    test "byte-faithful decision is independent of how :http1 was detected" do
      # Both legs land on the same `:http1` atom; selector cannot observe a
      # difference. Identity test asserting we don't accidentally branch on
      # something the selector doesn't have.
      assert PathSelector.select(:http1, nil, []) == :byte_faithful

      assert PathSelector.select(:http1, nil, allowed_outbound_protocols: [:http1]) ==
               :byte_faithful

      assert PathSelector.select(:http1, nil, allowed_outbound_protocols: [:https1]) ==
               :byte_faithful
    end

    test "force_parse_reserialize overrides regardless of inbound transport" do
      # Whether the inbound was plaintext or TLS, the tenant override wins.
      opts = [force_parse_reserialize: true]
      assert PathSelector.select(:http1, nil, opts) == :parse_reserialize
      assert PathSelector.select(:http1_websocket_upgrade, nil, opts) == :parse_reserialize
    end
  end

  describe "select/3 — telemetry" do
    test "emits telemetry event with the decision and metadata" do
      PathSelector.select(:http1, nil, [])
      assert_receive {:telemetry, @telemetry_event, _measurements, metadata}
      assert metadata.decision == :byte_faithful
      assert metadata.protocol == :http1
    end

    test "telemetry decision reflects forced parse-reserialize" do
      PathSelector.select(:http1, nil, force_parse_reserialize: true)
      assert_receive {:telemetry, @telemetry_event, _, %{decision: :parse_reserialize}}
    end
  end
end
