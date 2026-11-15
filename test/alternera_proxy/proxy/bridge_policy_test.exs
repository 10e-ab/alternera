defmodule AlterneraProxy.Proxy.BridgePolicyTest do
  @moduledoc """
  Contract test for AlterneraProxy.Proxy.BridgePolicy (feature 024 T001).

  The module under test does not exist yet; T004 will create it by lifting
  logic from `lib/alternera_proxy/proxy/mint_pool_http_client.ex:711-841`.
  Until T004 lands, this file fails to compile — that is the intended TDD
  failure for T001.

  Coverage follows `specs/024-streaming-bridging/contracts/bridge-policy.md`:
  4 policy modes × 8 bridge_key cells, both error tuples, and the small
  helpers (`bridge_key/2`, `inbound_protocol_version/1`,
  `outbound_protocol_version/1`).
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.BridgePolicy

  @tenant_id "tenant-bridge-policy-test"

  @outbound_protocols [:http1, :https1, :h2c, :h2]

  @inbound_strs ["HTTP/1.1", "HTTP/2"]

  # All 8 cells of the bridge_key matrix per contracts/bridge-policy.md.
  @all_bridge_keys [
    :http1_http1,
    :https1_https1,
    :http1_h2c,
    :https1_h2,
    :h2c_http1,
    :h2_https1,
    :h2c_h2c,
    :h2_h2
  ]

  defp opts(overrides) do
    Keyword.merge(
      [
        allowed_outbound_protocols_set: MapSet.new(@outbound_protocols),
        inbound_protocol: "HTTP/1.1",
        protocol_bridging: :any
      ],
      overrides
    )
  end

  describe "inbound_protocol_version/1" do
    test "HTTP/1.1 -> 1" do
      assert BridgePolicy.inbound_protocol_version("HTTP/1.1") == 1
    end

    test "HTTP/2 -> 2" do
      assert BridgePolicy.inbound_protocol_version("HTTP/2") == 2
    end

    test "unknown defaults to 2 (fail-closed)" do
      # An unrecognized inbound protocol fails closed to version 2 (the
      # restrictive direction), mirroring resolve_inbound_protocol/2's missing-key
      # default. Returning 1 would let `:upgrade_only` (inbound <= outbound) pass
      # for any H2 outbound, bypassing downgrade protection.
      assert BridgePolicy.inbound_protocol_version("HTTP/0.9") == 2
      assert BridgePolicy.inbound_protocol_version("garbage") == 2
    end
  end

  describe "outbound_protocol_version/1" do
    test "http1 / https1 -> 1, h2c / h2 -> 2" do
      assert BridgePolicy.outbound_protocol_version(:http1) == 1
      assert BridgePolicy.outbound_protocol_version(:https1) == 1
      assert BridgePolicy.outbound_protocol_version(:h2c) == 2
      assert BridgePolicy.outbound_protocol_version(:h2) == 2
    end
  end

  describe "bridge_key/2" do
    test "covers all 8 cells of the matrix" do
      assert BridgePolicy.bridge_key("HTTP/1.1", :http1) == :http1_http1
      assert BridgePolicy.bridge_key("HTTP/1.1", :https1) == :https1_https1
      assert BridgePolicy.bridge_key("HTTP/1.1", :h2c) == :http1_h2c
      assert BridgePolicy.bridge_key("HTTP/1.1", :h2) == :https1_h2
      assert BridgePolicy.bridge_key("HTTP/2", :http1) == :h2c_http1
      assert BridgePolicy.bridge_key("HTTP/2", :https1) == :h2_https1
      assert BridgePolicy.bridge_key("HTTP/2", :h2c) == :h2c_h2c
      assert BridgePolicy.bridge_key("HTTP/2", :h2) == :h2_h2
    end

    test "HTTP/1.0 inbound maps the same as HTTP/1.1 (not :unknown_bridge)" do
      # Without a dedicated clause, H1.0 inbound fell to :unknown_bridge and was
      # silently denied under :explicit policy even for tenants allowing the
      # equivalent H1.1 bridge.
      for outbound <- [:http1, :https1, :h2c, :h2] do
        assert BridgePolicy.bridge_key("HTTP/1.0", outbound) ==
                 BridgePolicy.bridge_key("HTTP/1.1", outbound)
      end

      refute BridgePolicy.bridge_key("HTTP/1.0", :http1) == :unknown_bridge
    end

    test "unknown inbound or outbound returns :unknown_bridge" do
      assert BridgePolicy.bridge_key("HTTP/3", :h2) == :unknown_bridge
      assert BridgePolicy.bridge_key("HTTP/1.1", :grpc) == :unknown_bridge
    end
  end

  describe "check_outbound_policy/3 — protocol-allowed gate" do
    test "returns :ok when outbound is in allowed_outbound_protocols_set" do
      for proto <- @outbound_protocols do
        assert BridgePolicy.check_outbound_policy(proto, opts([]), @tenant_id) == :ok
      end
    end

    test "returns {:error, :protocol_not_allowed} when outbound is not in the set" do
      restricted = opts(allowed_outbound_protocols_set: MapSet.new([:http1]))

      for proto <- [:https1, :h2c, :h2] do
        assert BridgePolicy.check_outbound_policy(proto, restricted, @tenant_id) ==
                 {:error, :protocol_not_allowed}
      end

      assert BridgePolicy.check_outbound_policy(:http1, restricted, @tenant_id) == :ok
    end

    test "fails closed when allowed_outbound_protocols_set is nil" do
      # A missing allow-set means a caller forgot to inject the tenant's
      # restrictions; the security control denies rather than silently granting
      # full protocol access (was a fail-open bypass before the 024 hardening).
      no_set = opts([]) |> Keyword.delete(:allowed_outbound_protocols_set)

      assert BridgePolicy.check_outbound_policy(:h2, no_set, @tenant_id) ==
               {:error, :protocol_not_allowed}
    end
  end

  describe "refusal_body/1" do
    # Every door answers a policy refusal with these words, so one refusal
    # reads the same at the H1 forward server, the H1 pool and the H2 codec.
    test "names each refusal in words and ends with its reason" do
      assert BridgePolicy.refusal_body(:protocol_not_allowed) ==
               "Outbound protocol not allowed for this tenant (protocol_not_allowed)"

      assert BridgePolicy.refusal_body(:bridge_not_allowed) ==
               "Protocol bridge not allowed for this tenant (bridge_not_allowed)"
    end
  end

  describe "check_bridge_policy/3 — mode :any" do
    test "accepts every (inbound, outbound) combination" do
      for inbound <- @inbound_strs, outbound <- @outbound_protocols do
        o = opts(inbound_protocol: inbound, protocol_bridging: :any)
        assert BridgePolicy.check_bridge_policy(outbound, o, @tenant_id) == :ok
      end
    end
  end

  describe "check_bridge_policy/3 — mode :same_only" do
    test "accepts same-version pairs (4 cells)" do
      for {inbound, outbound} <- [
            {"HTTP/1.1", :http1},
            {"HTTP/1.1", :https1},
            {"HTTP/2", :h2c},
            {"HTTP/2", :h2}
          ] do
        o = opts(inbound_protocol: inbound, protocol_bridging: :same_only)
        assert BridgePolicy.check_bridge_policy(outbound, o, @tenant_id) == :ok
      end
    end

    test "rejects cross-version pairs (4 cells)" do
      for {inbound, outbound} <- [
            {"HTTP/1.1", :h2c},
            {"HTTP/1.1", :h2},
            {"HTTP/2", :http1},
            {"HTTP/2", :https1}
          ] do
        o = opts(inbound_protocol: inbound, protocol_bridging: :same_only)

        assert BridgePolicy.check_bridge_policy(outbound, o, @tenant_id) ==
                 {:error, :bridge_not_allowed}
      end
    end
  end

  describe "check_bridge_policy/3 — mode :upgrade_only" do
    test "accepts same-version and H1→H2 (6 cells)" do
      for {inbound, outbound} <- [
            {"HTTP/1.1", :http1},
            {"HTTP/1.1", :https1},
            {"HTTP/1.1", :h2c},
            {"HTTP/1.1", :h2},
            {"HTTP/2", :h2c},
            {"HTTP/2", :h2}
          ] do
        o = opts(inbound_protocol: inbound, protocol_bridging: :upgrade_only)
        assert BridgePolicy.check_bridge_policy(outbound, o, @tenant_id) == :ok
      end
    end

    test "rejects H2→H1 downgrades (2 cells)" do
      for {inbound, outbound} <- [{"HTTP/2", :http1}, {"HTTP/2", :https1}] do
        o = opts(inbound_protocol: inbound, protocol_bridging: :upgrade_only)

        assert BridgePolicy.check_bridge_policy(outbound, o, @tenant_id) ==
                 {:error, :bridge_not_allowed}
      end
    end
  end

  describe "check_bridge_policy/3 — mode :explicit" do
    test "empty allowed_protocol_bridges rejects every cell" do
      for inbound <- @inbound_strs, outbound <- @outbound_protocols do
        o =
          opts(
            inbound_protocol: inbound,
            protocol_bridging: :explicit,
            allowed_protocol_bridges: []
          )

        assert BridgePolicy.check_bridge_policy(outbound, o, @tenant_id) ==
                 {:error, :bridge_not_allowed}
      end
    end

    test "full allow list accepts every cell" do
      for {inbound, outbound, _key} <- all_bridge_cells() do
        o =
          opts(
            inbound_protocol: inbound,
            protocol_bridging: :explicit,
            allowed_protocol_bridges: @all_bridge_keys
          )

        assert BridgePolicy.check_bridge_policy(outbound, o, @tenant_id) == :ok
      end
    end

    test "partial allow list accepts listed cells and rejects unlisted" do
      allowed = [:h2_https1, :https1_h2]

      for {inbound, outbound, key} <- all_bridge_cells() do
        o =
          opts(
            inbound_protocol: inbound,
            protocol_bridging: :explicit,
            allowed_protocol_bridges: allowed
          )

        if key in allowed do
          assert BridgePolicy.check_bridge_policy(outbound, o, @tenant_id) == :ok
        else
          assert BridgePolicy.check_bridge_policy(outbound, o, @tenant_id) ==
                   {:error, :bridge_not_allowed}
        end
      end
    end
  end

  describe "check_bridge_policy/3 — missing :inbound_protocol" do
    test "fails closed (assumes HTTP/2) under non-:any modes" do
      # No :inbound_protocol provided; resolver fails closed to "HTTP/2" so a
      # caller that forgets to inject it can never silently permit an H2→H1
      # downgrade. Under :same_only, that means outbound :h2c/:h2 is accepted
      # and :http1/:https1 is rejected as a bridge.
      o = opts(protocol_bridging: :same_only) |> Keyword.delete(:inbound_protocol)
      assert BridgePolicy.check_bridge_policy(:h2, o, @tenant_id) == :ok
      assert BridgePolicy.check_bridge_policy(:h2c, o, @tenant_id) == :ok

      assert BridgePolicy.check_bridge_policy(:http1, o, @tenant_id) ==
               {:error, :bridge_not_allowed}

      assert BridgePolicy.check_bridge_policy(:https1, o, @tenant_id) ==
               {:error, :bridge_not_allowed}
    end
  end

  describe "check_outbound_policy/3 — full integration with mode" do
    test "combines protocol-allowed and bridge-policy decisions" do
      # Tenant only allows :http1 outbound, mode :same_only, inbound HTTP/2:
      # protocol check fails before bridge check.
      o =
        opts(
          allowed_outbound_protocols_set: MapSet.new([:http1]),
          inbound_protocol: "HTTP/2",
          protocol_bridging: :same_only
        )

      assert BridgePolicy.check_outbound_policy(:h2, o, @tenant_id) ==
               {:error, :protocol_not_allowed}

      # Outbound is allowed but bridge mode refuses the combination.
      o2 =
        opts(
          allowed_outbound_protocols_set: MapSet.new([:http1, :h2]),
          inbound_protocol: "HTTP/2",
          protocol_bridging: :same_only
        )

      assert BridgePolicy.check_outbound_policy(:http1, o2, @tenant_id) ==
               {:error, :bridge_not_allowed}

      # Both checks pass.
      o3 =
        opts(
          allowed_outbound_protocols_set: MapSet.new([:http1, :h2]),
          inbound_protocol: "HTTP/2",
          protocol_bridging: :same_only
        )

      assert BridgePolicy.check_outbound_policy(:h2, o3, @tenant_id) == :ok
    end
  end

  # Enumerate all (inbound_str, outbound_atom, bridge_key) triples for matrix tests.
  defp all_bridge_cells do
    [
      {"HTTP/1.1", :http1, :http1_http1},
      {"HTTP/1.1", :https1, :https1_https1},
      {"HTTP/1.1", :h2c, :http1_h2c},
      {"HTTP/1.1", :h2, :https1_h2},
      {"HTTP/2", :http1, :h2c_http1},
      {"HTTP/2", :https1, :h2_https1},
      {"HTTP/2", :h2c, :h2c_h2c},
      {"HTTP/2", :h2, :h2_h2}
    ]
  end
end
