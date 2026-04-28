defmodule ReactiveProxy.Proxy.PathSelectorH2Test do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.PathSelector

  defp h2_eligible_opts(extra \\ []) do
    Keyword.merge(
      [
        force_parse_reserialize: false,
        allowed_outbound_protocols: [:h2, :https2],
        # Bypass the per-tenant opt-in gate for unit tests; production paths
        # require either a tenant in the allowlist or
        # :byte_faithful_h2_enabled_for_all.
        enable_byte_faithful_h2: true
      ],
      extra
    )
  end

  describe "decision tagging for byte-faithful H2 entry points" do
    test ":tls_alpn_h2 + eligible tenant → {:byte_faithful, :h2_alpn}" do
      assert PathSelector.select(:tls_alpn_h2, nil, h2_eligible_opts()) ==
               {:byte_faithful, :h2_alpn}
    end

    test ":http2_prior_knowledge + eligible tenant → {:byte_faithful, :h2_cleartext}" do
      assert PathSelector.select(:http2_prior_knowledge, nil, h2_eligible_opts()) ==
               {:byte_faithful, :h2_cleartext}
    end

    test ":http1_h2c_upgrade + eligible tenant → {:byte_faithful, :h2_upgrade}" do
      assert PathSelector.select(:http1_h2c_upgrade, nil, h2_eligible_opts()) ==
               {:byte_faithful, :h2_upgrade}
    end

    test "021's HTTP/1.1 byte-faithful decision is now tagged {:byte_faithful, :h1}" do
      opts = [force_parse_reserialize: false, allowed_outbound_protocols: [:http1, :https1]]
      assert PathSelector.select(:http1, nil, opts) == {:byte_faithful, :h1}
    end
  end

  describe "force_parse_reserialize override" do
    test "overrides any of the three H2 entry points → :parse_reserialize" do
      opts = h2_eligible_opts(force_parse_reserialize: true)

      for protocol <- [:tls_alpn_h2, :http2_prior_knowledge, :http1_h2c_upgrade] do
        assert PathSelector.select(protocol, nil, opts) == :parse_reserialize,
               "#{protocol} should fall back to :parse_reserialize when force_parse_reserialize: true"
      end
    end
  end

  describe "outbound protocol gating" do
    test "H2 inbound + allowed_outbound_protocols excludes H2 variants → :parse_reserialize" do
      opts = [force_parse_reserialize: false, allowed_outbound_protocols: [:http1, :https1]]

      for protocol <- [:tls_alpn_h2, :http2_prior_knowledge, :http1_h2c_upgrade] do
        assert PathSelector.select(protocol, nil, opts) == :parse_reserialize,
               "#{protocol} requires :h2/:https2 in allowed_outbound_protocols to byte-faithful-forward"
      end
    end
  end

  describe "telemetry decision metadata" do
    test "[:reactive_proxy, :path_selector, :decision] metadata includes :entry_point for H2 cases" do
      parent = self()
      handler_id = {:path_selector_h2_test, System.unique_integer()}

      :telemetry.attach(
        handler_id,
        [:reactive_proxy, :path_selector, :decision],
        fn _name, _measurements, metadata, _config ->
          send(parent, {:decision_metadata, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      _ = PathSelector.select(:tls_alpn_h2, nil, h2_eligible_opts())
      assert_receive {:decision_metadata, metadata}, 200
      assert metadata[:entry_point] == :h2_alpn
    end
  end
end
