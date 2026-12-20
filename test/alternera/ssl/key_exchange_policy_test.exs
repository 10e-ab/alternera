defmodule Alternera.SSL.KeyExchangePolicyTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.H2Connector
  alias Alternera.Proxy.Streaming.UpstreamTlsResumption
  alias Alternera.Proxy.UpstreamFailure
  alias Alternera.SSL.KeyExchange
  alias Alternera.SSL.KeyExchangePolicy

  @upstream_require %{key_exchange_upstream: :require, key_exchange_upstream_report_only: false}
  @upstream_report %{key_exchange_upstream: :require, key_exchange_upstream_report_only: true}

  defp exception(pattern, direction, setting),
    do: %{"pattern" => pattern, "direction" => direction, "setting" => setting, "reason" => "r"}

  describe "site_mode_for/3" do
    @client_report %{key_exchange_client: :require, key_exchange_client_report_only: true}

    test "a site with no setting of its own follows the tenant's client setting" do
      assert KeyExchangePolicy.site_mode_for(@client_report, %{}, "shop.example") == :report

      assert KeyExchangePolicy.site_mode_for(
               @client_report,
               %{key_exchange_client: nil, key_exchange_client_report_only: false},
               "shop.example"
             ) == :report

      assert KeyExchangePolicy.site_mode_for(nil, %{}, "shop.example") == :prefer
    end

    test "a site's own setting wins over the tenant's, with its own report-only flag" do
      prefer = %{key_exchange_client: :prefer, key_exchange_client_report_only: true}
      report = %{key_exchange_client: :require, key_exchange_client_report_only: true}
      enforced = %{key_exchange_client: :require, key_exchange_client_report_only: false}

      assert KeyExchangePolicy.site_mode_for(@client_report, prefer, "shop.example") == :prefer
      assert KeyExchangePolicy.site_mode_for(%{}, report, "shop.example") == :report
      assert KeyExchangePolicy.site_mode_for(%{}, enforced, "shop.example") == :require
      assert KeyExchangePolicy.site_mode_for(nil, enforced, "shop.example") == :require
    end

    test "a client exception for the host wins over the site's own setting" do
      settings = %{
        key_exchange_exceptions: [
          exception("*.bank.example", "client", "require"),
          exception("old.bank.example", "client", "classical_only"),
          exception("api.bank.example", "upstream", "allow_classical")
        ]
      }

      prefer = %{key_exchange_client: :prefer}

      assert KeyExchangePolicy.site_mode_for(settings, prefer, "cards.bank.example") == :require

      assert KeyExchangePolicy.site_mode_for(settings, prefer, "old.bank.example") ==
               :classical_only

      # An upstream exception does not touch a client.
      assert KeyExchangePolicy.site_mode_for(settings, prefer, "api.bank.example") == :require
      assert KeyExchangePolicy.site_mode_for(settings, prefer, "shop.example") == :prefer
    end

    test "site_setting/1 says whether a site has a setting of its own" do
      assert KeyExchangePolicy.site_setting(%{key_exchange_client: nil}) == nil
      assert KeyExchangePolicy.site_setting(%{}) == nil

      assert KeyExchangePolicy.site_setting(%{key_exchange_client: :require}) ==
               {:require, true}

      assert KeyExchangePolicy.site_setting(%{
               key_exchange_client: :require,
               key_exchange_client_report_only: false
             }) == {:require, false}
    end
  end

  describe "mode_for/3" do
    test "Prefer is the default, and a tenant with no settings is Prefer" do
      assert KeyExchangePolicy.mode_for(%{}, :upstream, "api.example.com") == :prefer
      assert KeyExchangePolicy.mode_for(%{}, :client, "api.example.com") == :prefer
      assert KeyExchangePolicy.mode_for(nil, :upstream, "api.example.com") == :prefer
      assert KeyExchangePolicy.mode(nil, :upstream, "api.example.com") == :prefer
    end

    test "Require is report-only unless report-only is turned off" do
      assert KeyExchangePolicy.mode_for(@upstream_report, :upstream, "a.example") == :report
      assert KeyExchangePolicy.mode_for(@upstream_require, :upstream, "a.example") == :require

      assert KeyExchangePolicy.mode_for(
               %{key_exchange_upstream: :require},
               :upstream,
               "a.example"
             ) ==
               :report
    end

    test "each direction reads its own setting" do
      settings = %{key_exchange_client: :require, key_exchange_client_report_only: false}

      assert KeyExchangePolicy.mode_for(settings, :client, "a.example") == :require
      assert KeyExchangePolicy.mode_for(settings, :upstream, "a.example") == :prefer
    end

    test "an exception replaces the direction's setting for the hosts it matches" do
      settings =
        Map.put(@upstream_require, :key_exchange_exceptions, [
          exception("legacy.example.com", "upstream", "allow_classical"),
          exception("*.printers.example", "upstream", "classical_only"),
          exception("bank.example", "client", "require")
        ])

      assert KeyExchangePolicy.mode_for(settings, :upstream, "legacy.example.com") == :prefer
      assert KeyExchangePolicy.mode_for(settings, :upstream, "LEGACY.example.com") == :prefer

      assert KeyExchangePolicy.mode_for(settings, :upstream, "a.b.printers.example") ==
               :classical_only

      assert KeyExchangePolicy.mode_for(settings, :upstream, "printers.example") == :require
      assert KeyExchangePolicy.mode_for(settings, :upstream, "other.example") == :require
      # An exception names one direction only.
      assert KeyExchangePolicy.mode_for(settings, :upstream, "bank.example") == :require
      assert KeyExchangePolicy.mode_for(settings, :client, "bank.example") == :require
      assert KeyExchangePolicy.mode_for(settings, :client, "legacy.example.com") == :prefer
    end

    test "a Require exception is enforced even when the tenant is report-only" do
      settings =
        Map.put(@upstream_report, :key_exchange_exceptions, [
          exception("*.bank.example", "upstream", "require")
        ])

      assert KeyExchangePolicy.mode_for(settings, :upstream, "api.bank.example") == :require
      assert KeyExchangePolicy.mode_for(settings, :upstream, "shop.example") == :report
    end

    test "an exact host wins over a wildcard, and a longer wildcard over a shorter one" do
      exceptions = [
        exception("*.example.com", "upstream", "classical_only"),
        exception("*.api.example.com", "upstream", "require"),
        exception("old.api.example.com", "upstream", "allow_classical")
      ]

      settings = %{key_exchange_exceptions: exceptions}

      assert KeyExchangePolicy.mode_for(settings, :upstream, "www.example.com") == :classical_only
      assert KeyExchangePolicy.mode_for(settings, :upstream, "v2.api.example.com") == :require
      assert KeyExchangePolicy.mode_for(settings, :upstream, "old.api.example.com") == :prefer
    end

    test "a host with the root's trailing dot matches its exception" do
      settings = %{
        key_exchange_upstream: :require,
        key_exchange_upstream_report_only: false,
        key_exchange_exceptions: [exception("legacy.example.com", "upstream", "allow_classical")]
      }

      assert KeyExchangePolicy.mode_for(settings, :upstream, "Legacy.Example.com.") == :prefer
      assert KeyExchangePolicy.mode_for(settings, :upstream, "other.example.com.") == :require
    end

    test "a leg with no host gets the direction's setting" do
      settings =
        Map.put(@upstream_require, :key_exchange_exceptions, [
          exception("*.example.com", "upstream", "allow_classical")
        ])

      assert KeyExchangePolicy.mode_for(settings, :upstream, nil) == :require
    end
  end

  describe "ssl options" do
    test "Prefer and report-only keep OTP's groups" do
      assert KeyExchangePolicy.upstream_ssl_options(:prefer, :tls12) == []
      assert KeyExchangePolicy.upstream_ssl_options(:report, :tls12) == []
      assert KeyExchangePolicy.upstream_ssl_options(:prefer, :tls13) == [versions: [:"tlsv1.3"]]
    end

    test "Require offers only the hybrid groups over TLS 1.3" do
      opts = KeyExchangePolicy.upstream_ssl_options(:require, :tls12)

      assert opts[:versions] == [:"tlsv1.3"]
      assert :x25519mlkem768 in opts[:supported_groups]
      assert Enum.all?(opts[:supported_groups], &KeyExchange.post_quantum?/1)
    end

    test "Classical only takes every post-quantum group out" do
      opts = KeyExchangePolicy.server_ssl_options(:classical_only, :tls12)

      assert opts[:versions] == [:"tlsv1.3", :"tlsv1.2"]
      assert :x25519 in opts[:supported_groups]
      refute Enum.any?(opts[:supported_groups], &KeyExchange.post_quantum?/1)

      # A TLS 1.3 minimum narrows the versions and keeps the classical groups.
      tls13 = KeyExchangePolicy.upstream_ssl_options(:classical_only, :tls13)
      assert tls13[:versions] == [:"tlsv1.3"]
      assert tls13[:supported_groups] == opts[:supported_groups]
    end

    test "over_base/2 lets the added options replace the base's" do
      base = [:binary, active: false, versions: [:"tlsv1.3", :"tlsv1.2"]]

      assert KeyExchangePolicy.over_base(base, versions: [:"tlsv1.3"]) ==
               [:binary, active: false, versions: [:"tlsv1.3"]]

      assert KeyExchangePolicy.over_base(base, []) == base
    end
  end

  test "would_refuse?/2 marks only a report-only leg that was not post-quantum" do
    assert KeyExchangePolicy.would_refuse?(:report, :classical)
    assert KeyExchangePolicy.would_refuse?(:report, :tls12)
    refute KeyExchangePolicy.would_refuse?(:report, :post_quantum)
    refute KeyExchangePolicy.would_refuse?(:report, nil)
    refute KeyExchangePolicy.would_refuse?(:prefer, :classical)
    refute KeyExchangePolicy.would_refuse?(:require, :classical)
  end

  test "refuse_client_hello?/2 refuses a Require client that offered no hybrid" do
    assert KeyExchangePolicy.refuse_client_hello?(:require, false)
    refute KeyExchangePolicy.refuse_client_hello?(:require, true)
    refute KeyExchangePolicy.refuse_client_hello?(:require, nil)
    refute KeyExchangePolicy.refuse_client_hello?(:report, false)
  end

  describe "explain_dial_error/2" do
    @no_group {:tls_alert, {:insufficient_security, ~c"received SERVER ALERT"}}
    @no_version {:tls_alert, {:protocol_version, ~c"received SERVER ALERT"}}

    test "names a refusal the policy's options caused" do
      require_opts = KeyExchangePolicy.upstream_ssl_options(:require, :tls12)
      tls13_opts = KeyExchangePolicy.upstream_ssl_options(:prefer, :tls13)

      assert {:key_exchange_refused, @no_group} =
               KeyExchangePolicy.explain_dial_error(@no_group, require_opts)

      assert {:key_exchange_refused, @no_version} =
               KeyExchangePolicy.explain_dial_error(@no_version, require_opts)

      assert {:tls_version_refused, @no_version} =
               KeyExchangePolicy.explain_dial_error(@no_version, tls13_opts)
    end

    test "names a handshake failure the server sent, not one this side generated" do
      require_opts = KeyExchangePolicy.upstream_ssl_options(:require, :tls12)

      received =
        {:tls_alert,
         {:handshake_failure,
          ~c"TLS client: In state wait_sh received SERVER ALERT: Fatal - Handshake Failure\n"}}

      generated =
        {:tls_alert, {:handshake_failure, ~c"TLS client: generated CLIENT ALERT: Fatal - x"}}

      assert {:key_exchange_refused, ^received} =
               KeyExchangePolicy.explain_dial_error(received, require_opts)

      assert KeyExchangePolicy.explain_dial_error(generated, require_opts) == generated
      assert KeyExchangePolicy.explain_dial_error(received, []) == received
    end

    test "leaves every other error as it is" do
      assert KeyExchangePolicy.explain_dial_error(@no_group, []) == @no_group
      assert KeyExchangePolicy.explain_dial_error(@no_version, []) == @no_version
      assert KeyExchangePolicy.explain_dial_error(:timeout, versions: [:"tlsv1.3"]) == :timeout

      unknown_ca = {:tls_alert, {:unknown_ca, ~c"x"}}

      assert KeyExchangePolicy.explain_dial_error(
               unknown_ca,
               KeyExchangePolicy.upstream_ssl_options(:require, :tls12)
             ) == unknown_ca
    end

    # A runtime without ML-KEM (OTP before 28, an OpenSSL without it):
    # Require offers no group, `:ssl` refuses the options, and the leg fails
    # closed with the policy named rather than an options error.
    test "names Require on a runtime with no post-quantum group" do
      assert KeyExchangePolicy.hybrid_groups([:x25519, :secp256r1]) == []
      assert KeyExchangePolicy.hybrid_groups(:ssl.groups()) != []

      empty = [versions: [:"tlsv1.3"], supported_groups: []]

      assert {:error, {:options, {:supported_groups, :none_valid}} = refused} =
               :ssl.connect(~c"localhost", 1, [verify: :verify_none] ++ empty, 1_000)

      assert {:key_exchange_refused, :no_post_quantum_group} =
               KeyExchangePolicy.explain_dial_error(refused, empty)

      # The dialers redact the option's value before asking.
      assert {:key_exchange_refused, :no_post_quantum_group} =
               KeyExchangePolicy.explain_dial_error(
                 {:options, {:supported_groups, :redacted}},
                 empty
               )

      # The same error from options the policy did not empty is left alone.
      assert KeyExchangePolicy.explain_dial_error(refused, supported_groups: [:nonsense]) ==
               refused

      assert UpstreamFailure.dial_failure_body(
               "erp.example",
               443,
               {:tls_connect_failed, {:key_exchange_refused, :no_post_quantum_group}}
             ) =~ "runtime offers no post-quantum key exchange"
    end

    test "the 502 body says the policy refused it" do
      body =
        UpstreamFailure.dial_failure_body(
          "erp.example",
          443,
          {:tls_connect_failed, {:key_exchange_refused, @no_group}}
        )

      assert body ==
               "TLS handshake failed for erp.example:443 - the server refused a handshake " <>
                 "that offered only a post-quantum key exchange, which the tenant's key " <>
                 "exchange policy requires"

      assert UpstreamFailure.dial_failure_body(
               "erp.example",
               443,
               {:tls_version_refused, @no_version}
             ) =~ "cannot use TLS 1.3"
    end
  end

  describe "validate_exceptions/1" do
    test "normalises a valid list" do
      assert {:ok, [%{"pattern" => "*.example.com", "reason" => "Old box"}]} =
               KeyExchangePolicy.validate_exceptions([
                 %{
                   "pattern" => " *.Example.com ",
                   "direction" => "upstream",
                   "setting" => "allow_classical",
                   "reason" => " Old box "
                 }
               ])
    end

    test "refuses a missing reason, a bad pattern, a bad setting and a duplicate" do
      valid = exception("a.example", "upstream", "require")

      assert {:error, "Every exception needs a reason."} =
               KeyExchangePolicy.validate_exceptions([%{valid | "reason" => " "}])

      assert {:error, "a*b.example is not a host or a *.domain pattern."} =
               KeyExchangePolicy.validate_exceptions([%{valid | "pattern" => "a*b.example"}])

      assert {:error, "An exception's setting must be" <> _} =
               KeyExchangePolicy.validate_exceptions([%{valid | "setting" => "off"}])

      assert {:error, "An exception's direction must be" <> _} =
               KeyExchangePolicy.validate_exceptions([%{valid | "direction" => "both"}])

      assert {:error, "a.example already has an exception for the upstream direction."} =
               KeyExchangePolicy.validate_exceptions([valid, valid])

      assert {:ok, [_, _]} =
               KeyExchangePolicy.validate_exceptions([
                 valid,
                 %{valid | "direction" => "client"}
               ])
    end
  end

  # Real handshakes on loopback: what the options make OTP do.
  describe "handshakes" do
    setup do
      %{server_config: server_config} =
        :public_key.pkix_test_data(%{
          server_chain: %{
            root: [{:key, {:rsa, 2048, 65_537}}],
            peer: [{:key, {:rsa, 2048, 65_537}}]
          },
          client_chain: %{
            root: [{:key, {:rsa, 2048, 65_537}}],
            peer: [{:key, {:rsa, 2048, 65_537}}]
          }
        })

      %{server_opts: Keyword.take(server_config, [:cert, :key, :cacerts])}
    end

    test "a Require dial is refused by a server that has no hybrid group", %{server_opts: server} do
      port = serve(server ++ [supported_groups: [:x25519, :secp256r1]])

      assert {:error, _} = dial(port, KeyExchangePolicy.upstream_ssl_options(:require, :tls12))
    end

    test "a Prefer dial to the same server agrees a classical group", %{server_opts: server} do
      port = serve(server ++ [supported_groups: [:x25519, :secp256r1]])

      assert {:ok, :x25519} = dial(port, KeyExchangePolicy.upstream_ssl_options(:prefer, :tls12))
    end

    test "a Require dial to a server with the hybrid agrees it", %{server_opts: server} do
      port = serve(server)

      assert {:ok, :x25519mlkem768} =
               dial(port, KeyExchangePolicy.upstream_ssl_options(:require, :tls12))
    end

    test "a Classical only dial never agrees the hybrid", %{server_opts: server} do
      port = serve(server)

      assert {:ok, group} =
               dial(port, KeyExchangePolicy.upstream_ssl_options(:classical_only, :tls12))

      refute KeyExchange.post_quantum?(group)
    end

    # The dialers' and the MITM handshake's own bases carry TLS 1.2 options
    # (`reuse_sessions`, `secure_renegotiate`) that `:ssl` refuses beside
    # TLS 1.3 alone: Require and a TLS 1.3 minimum must still connect.
    test "a Require dial with a dialer's own base options connects", %{server_opts: server} do
      for policy <- [
            KeyExchangePolicy.upstream_ssl_options(:require, :tls12),
            KeyExchangePolicy.upstream_ssl_options(:prefer, :tls13)
          ] do
        h2 =
          H2Connector.tls_connect_base_options("localhost")
          |> Keyword.merge(verify: :verify_none)
          |> Keyword.merge(policy)
          |> UpstreamTlsResumption.enforce()

        h1 =
          [:binary, active: false, versions: [:"tlsv1.3", :"tlsv1.2"], verify: :verify_none]
          |> KeyExchangePolicy.over_base(policy)
          |> UpstreamTlsResumption.enforce()

        for opts <- [h2, h1] do
          refute Keyword.has_key?(opts, :reuse_sessions)
          port = serve(server)
          assert {:ok, socket} = :ssl.connect(~c"localhost", port, opts, 5_000)
          :ssl.close(socket)
        end
      end
    end

    test "a server base with TLS 1.2 options takes Require", %{server_opts: server} do
      base = [reuse_sessions: true, secure_renegotiate: true, versions: [:"tlsv1.3", :"tlsv1.2"]]

      opts =
        KeyExchangePolicy.over_base(base, KeyExchangePolicy.server_ssl_options(:require, :tls12))

      refute Keyword.has_key?(opts, :reuse_sessions)
      refute Keyword.has_key?(opts, :secure_renegotiate)
      port = serve(server ++ opts)
      assert {:ok, :x25519mlkem768} = dial(port, [])
    end

    test "options given at handshake_continue narrow a server paused at the hello",
         %{server_opts: server} do
      # The reverse-site listener pauses at the hello and adds the policy's
      # options when it continues.
      port = serve_paused(server, KeyExchangePolicy.server_ssl_options(:require, :tls12))
      assert {:error, _} = dial(port, supported_groups: [:x25519, :secp256r1])

      port = serve_paused(server, KeyExchangePolicy.server_ssl_options(:classical_only, :tls12))
      assert {:ok, group} = dial(port, [])
      refute KeyExchange.post_quantum?(group)

      port = serve_paused(server, KeyExchangePolicy.server_ssl_options(:prefer, :tls13))
      assert {:error, _} = dial(port, versions: [:"tlsv1.2"])
    end
  end

  defp serve(server_opts) do
    {:ok, listen} = :ssl.listen(0, server_opts ++ [active: false, reuseaddr: true])
    {:ok, {_, port}} = :ssl.sockname(listen)

    spawn_link(fn ->
      {:ok, socket} = :ssl.transport_accept(listen, 5_000)
      _ = :ssl.handshake(socket, 5_000)
      Process.sleep(500)
    end)

    port
  end

  defp serve_paused(server_opts, continue_opts) do
    {:ok, listen} =
      :ssl.listen(0, server_opts ++ [active: false, reuseaddr: true, handshake: :hello])

    {:ok, {_, port}} = :ssl.sockname(listen)

    spawn_link(fn ->
      {:ok, socket} = :ssl.transport_accept(listen, 5_000)

      case :ssl.handshake(socket, 5_000) do
        {:ok, hello, _extensions} -> _ = :ssl.handshake_continue(hello, continue_opts, 5_000)
        _ -> :ok
      end

      Process.sleep(500)
    end)

    port
  end

  defp dial(port, opts) do
    base = [verify: :verify_none, active: false, versions: [:"tlsv1.3", :"tlsv1.2"]]

    case :ssl.connect(~c"localhost", port, KeyExchangePolicy.over_base(base, opts), 5_000) do
      {:ok, socket} ->
        {:ok, info} = :ssl.connection_information(socket, [:selected_group])
        :ssl.close(socket)
        {:ok, info[:selected_group]}

      {:error, _} = error ->
        error
    end
  end
end
