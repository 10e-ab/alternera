defmodule Alternera.SSL.CertificateVerifierTrustStoreTest do
  @moduledoc """
  The trust store end to end: a local TLS listener presents a leaf under an
  intermediate under a root, and the dial uses the options the verifier
  builds. Turning the root off, or blocking any certificate of the chain,
  refuses the dial; a tenant's own distrust refuses that tenant's dials alone.
  """
  # async: false — swaps the VM-global trust snapshot (:persistent_term).
  use Alternera.DataCase, async: false

  alias Alternera.SSL.{CertificateVerifier, TrustStore, X509}

  setup do
    previous = TrustStore.snapshot()

    on_exit(fn ->
      if previous, do: TrustStore.put_snapshot(previous), else: TrustStore.clear_snapshot()
    end)

    san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, ~c"localhost"}]}

    %{server_config: server_config} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: strong(),
          intermediates: [strong()],
          peer: [extensions: [san]] ++ strong()
        },
        client_chain: %{root: strong(), intermediates: [], peer: strong()}
      })

    # The generated server side asks for a client certificate; this one does not.
    listen_config =
      Keyword.drop(server_config, [:verify, :fail_if_no_peer_cert]) ++ [verify: :verify_none]

    {:ok, listener} = :ssl.listen(0, [:binary, active: false, reuseaddr: true] ++ listen_config)
    {:ok, {_ip, port}} = :ssl.sockname(listener)
    acceptor = spawn(fn -> accept_loop(listener) end)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      :ssl.close(listener)
    end)

    {leaf, intermediate, root} = chain(server_config)
    assert root != intermediate

    %{port: port, root: root, intermediate: intermediate, leaf: leaf}
  end

  # The defaults (SHA-1, small RSA) are refused by TLS 1.3.
  defp strong, do: [digest: :sha256, key: {:namedCurve, :secp256r1}]

  # The server's `cacerts` hold its intermediate and root, and the client
  # chain's root too: each is found by who issued whom.
  defp chain(server_config) do
    leaf = server_config[:cert]

    issuer_of = fn der ->
      Enum.find(server_config[:cacerts], &:public_key.pkix_is_issuer(der, &1))
    end

    intermediate = issuer_of.(leaf)
    root = issuer_of.(intermediate)
    {leaf, intermediate, root}
  end

  defp accept_loop(listener) do
    case :ssl.transport_accept(listener) do
      {:ok, transport} ->
        _ = :ssl.handshake(transport, 5_000)
        accept_loop(listener)

      _ ->
        :ok
    end
  end

  # The host's store holds the test root; a row only carries a decision.
  defp store(der, status \\ :enabled),
    do:
      TrustStore.build(
        [der],
        [%{fingerprint_sha256: X509.fingerprint(der), status: status}],
        [],
        []
      )

  defp block(der), do: %{fingerprint_sha256: X509.fingerprint(der)}

  defp dial(opts, port) do
    case :ssl.connect(~c"localhost", port, [:binary, active: false] ++ opts, 5_000) do
      {:ok, socket} ->
        :ssl.close(socket)
        :ok

      {:error, _reason} = error ->
        error
    end
  end

  test "a dial verifies against the enabled roots", ctx do
    TrustStore.put_snapshot(store(ctx.root))
    assert :ok = dial(CertificateVerifier.default_ssl_options("localhost"), ctx.port)
  end

  test "a disabled root is no anchor", ctx do
    TrustStore.put_snapshot(store(ctx.root, :disabled))
    assert {:error, _} = dial(CertificateVerifier.default_ssl_options("localhost"), ctx.port)
  end

  for position <- [:root, :intermediate, :leaf] do
    test "a blocked #{position} refuses the chain", ctx do
      der = Map.fetch!(ctx, unquote(position))
      TrustStore.put_snapshot(TrustStore.build([ctx.root], [], [block(der)], []))

      assert {:error, _} = dial(CertificateVerifier.default_ssl_options("localhost"), ctx.port)
    end
  end

  test "a tenant's own distrust refuses that tenant's dial alone", ctx do
    tenant = Alternera.TestHelpers.create_tenant(%{ssl_verification_mode: :verify_peer})
    other = Alternera.TestHelpers.create_tenant(%{ssl_verification_mode: :verify_peer})

    TrustStore.put_snapshot(
      TrustStore.build(
        [ctx.root],
        [],
        [],
        [%{tenant_id: tenant.id, fingerprint_sha256: X509.fingerprint(ctx.intermediate)}]
      )
    )

    {:ok, tenant_opts} =
      CertificateVerifier.get_ssl_options(tenant.id, "localhost", cache_ssl_settings?: false)

    {:ok, other_opts} =
      CertificateVerifier.get_ssl_options(other.id, "localhost", cache_ssl_settings?: false)

    assert {:error, _} = dial(tenant_opts, ctx.port)
    assert :ok = dial(other_opts, ctx.port)
  end

  test "a hostname mismatch still fails with a blocklist in force", ctx do
    TrustStore.put_snapshot(
      TrustStore.build([ctx.root], [], [block(:crypto.strong_rand_bytes(32))], [])
    )

    assert :ok = dial(CertificateVerifier.default_ssl_options("localhost"), ctx.port)

    opts = CertificateVerifier.default_ssl_options("elsewhere.example")
    assert {:error, _} = dial(opts, ctx.port)
  end

  test "a certificate that cannot be fingerprinted is refused, not let through" do
    state = %{distrusted: MapSet.new(["00"]), inner: nil}

    assert {:fail, {:bad_cert, :unfingerprintable}} =
             CertificateVerifier.verify_not_distrusted(:not_a_certificate, :valid, state)
  end

  # With no `cacerts` at all Mint adds the operating system's roots, so a
  # tenant that trusts its own CAs only would trust every public one.
  test "a tenant that trusts its own CAs only, and has none, trusts nothing" do
    tenant =
      Alternera.TestHelpers.create_tenant(%{ssl_verification_mode: :verify_peer_custom_ca})

    {:ok, opts} =
      CertificateVerifier.get_ssl_options(tenant.id, "localhost", cache_ssl_settings?: false)

    assert Keyword.fetch(opts, :cacerts) == {:ok, []}
  end
end
