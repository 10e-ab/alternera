defmodule Alternera.SSL.CertificateVerifierIssuerAnchorTest do
  @moduledoc """
  A certificate in a tenant's own trust list signs for other hosts only when
  it is a CA, and a CA stored for one host (a self-signed certificate
  extracted from it) signs for that host only. Otherwise whoever holds the
  key of one trusted server could issue a certificate for any other upstream
  of the tenant: OTP checks neither `basicConstraints` nor a host on a
  trust anchor.

  End to end against a local TLS listener, dialed under the options the
  verifier builds for a hostname.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.Tenant
  alias Alternera.SSL.CertificateVerifier
  alias X509.Certificate.Extension

  @trusted_host "dev-box.internal.example"
  @other_host "payments.partner.example"

  setup do
    {:ok, tenant} =
      Tenant.create(
        %{
          name: "Issuer Anchor #{System.unique_integer([:positive])}",
          ssl_verification_mode: :verify_peer_custom_ca,
          ssl_skip_verification_hostnames: []
        },
        authorize?: false
      )

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{tenant: tenant}
  end

  describe "a trusted server certificate that is not a CA" do
    setup ctx do
      leaf = self_signed(@trusted_host, :server)
      trust!(ctx, leaf, @trusted_host)
      %{leaf: leaf}
    end

    test "still stands as its own host's certificate", ctx do
      port = listen([ctx.leaf.der], ctx.leaf.key)
      assert :ok = dial(ctx, port, @trusted_host)
    end

    test "does not sign for another host, with the chain presented", ctx do
      forged = issued(@other_host, ctx.leaf)
      port = listen([forged.der, ctx.leaf.der], forged.key)

      assert {:error, _reason} = dial(ctx, port, @other_host)
    end

    test "does not sign for another host, with the leaf alone presented", ctx do
      forged = issued(@other_host, ctx.leaf)
      port = listen([forged.der], forged.key)

      assert {:error, _reason} = dial(ctx, port, @other_host)
    end

    test "does not sign for its own host either", ctx do
      forged = issued(@trusted_host, ctx.leaf)
      port = listen([forged.der, ctx.leaf.der], forged.key)

      assert {:error, _reason} = dial(ctx, port, @trusted_host)
    end
  end

  describe "a self-signed CA certificate stored for one host" do
    setup ctx do
      root = self_signed(@trusted_host, :root_ca)
      trust!(ctx, root, @trusted_host)
      %{root: root}
    end

    test "stands as that host's certificate", ctx do
      port = listen([ctx.root.der], ctx.root.key)
      assert :ok = dial(ctx, port, @trusted_host)
    end

    test "signs for that host", ctx do
      leaf = issued(@trusted_host, ctx.root)
      port = listen([leaf.der, ctx.root.der], leaf.key)

      assert :ok = dial(ctx, port, @trusted_host)
    end

    test "does not sign for another host", ctx do
      forged = issued(@other_host, ctx.root)

      port = listen([forged.der, ctx.root.der], forged.key)
      assert {:error, _reason} = dial(ctx, port, @other_host)

      port = listen([forged.der], forged.key)
      assert {:error, _reason} = dial(ctx, port, @other_host)
    end
  end

  describe "a CA certificate pinned to a host spelled otherwise" do
    test "signs for the host however its pin is cased or dotted", ctx do
      root = self_signed(@trusted_host, :root_ca)
      trust!(ctx, root, String.upcase(@trusted_host) <> ".")

      leaf = issued(@trusted_host, root)
      port = listen([leaf.der, root.der], leaf.key)
      assert :ok = dial(ctx, port, @trusted_host)

      forged = issued(@other_host, root)
      port = listen([forged.der, root.der], forged.key)
      assert {:error, _reason} = dial(ctx, port, @other_host)
    end
  end

  describe "a CA certificate stored with no host" do
    test "signs for any host", ctx do
      root = self_signed("Internal Root", :root_ca)
      trust!(ctx, root, nil)

      for host <- [@trusted_host, @other_host] do
        leaf = issued(host, root)

        port = listen([leaf.der, root.der], leaf.key)
        assert :ok = dial(ctx, port, host)

        port = listen([leaf.der], leaf.key)
        assert :ok = dial(ctx, port, host)
      end
    end

    test "an intermediate CA signs for any host without its root", ctx do
      root = self_signed("Internal Root", :root_ca)
      intermediate = issued("Internal Issuing CA", root, :ca)
      trust!(ctx, intermediate, nil)

      leaf = issued(@other_host, intermediate)
      port = listen([leaf.der, intermediate.der], leaf.key)

      assert :ok = dial(ctx, port, @other_host)
    end
  end

  # ── certificates ─────────────────────────────────────────────────────────

  defp self_signed(name, template) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=#{name}",
        template: template,
        extensions: [subject_alt_name: Extension.subject_alt_name([name])]
      )

    %{key: key, cert: cert, der: X509.Certificate.to_der(cert), name: name}
  end

  defp issued(name, issuer, template \\ :server) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.new(
        X509.PublicKey.derive(key),
        "/CN=#{name}",
        issuer.cert,
        issuer.key,
        template: template,
        extensions: [subject_alt_name: Extension.subject_alt_name([name])]
      )

    %{key: key, cert: cert, der: X509.Certificate.to_der(cert), name: name}
  end

  defp trust!(ctx, certificate, pinned_host) do
    attrs = %{
      tenant_id: ctx.tenant.id,
      name: "trusted #{certificate.name}",
      cert_pem: X509.Certificate.to_pem(certificate.cert),
      subject: "CN=#{certificate.name}",
      issuer: "CN=#{certificate.name}",
      valid_from: DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.truncate(:second),
      valid_until: DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second),
      serial_number: "01",
      fingerprint_sha256: Base.encode16(:crypto.hash(:sha256, certificate.der), case: :lower),
      key_type: "ec",
      key_size: 256
    }

    attrs = if pinned_host, do: Map.put(attrs, :pinned_host, pinned_host), else: attrs

    Alternera.SSL.UpstreamCaCertificate
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  # ── listener and dial ────────────────────────────────────────────────────

  # A TLS listener that presents `chain` (the server's certificate first).
  defp listen(chain, key) do
    {:ok, lsock} =
      :ssl.listen(0,
        cert: chain,
        key: {:ECPrivateKey, X509.PrivateKey.to_der(key)},
        active: false,
        mode: :binary,
        reuseaddr: true
      )

    {:ok, {_addr, port}} = :ssl.sockname(lsock)
    acceptor = spawn(fn -> accept_loop(lsock) end)

    on_exit(fn ->
      :ssl.close(lsock)
      Process.exit(acceptor, :kill)
    end)

    port
  end

  # Dials the listener the way an upstream dial does: the verifier's options
  # for `hostname`, on a connection to the listener's address.
  defp dial(ctx, port, hostname) do
    {:ok, ssl_opts} =
      CertificateVerifier.get_ssl_options(ctx.tenant.id, hostname, cache_ssl_settings?: false)

    case :ssl.connect({127, 0, 0, 1}, port, [:binary, {:active, false} | ssl_opts], 5_000) do
      {:ok, socket} ->
        :ssl.close(socket)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp accept_loop(lsock) do
    with {:ok, tsock} <- :ssl.transport_accept(lsock),
         {:ok, ssock} <- :ssl.handshake(tsock, 5_000) do
      _ = :ssl.recv(ssock, 0, 2_000)
      :ssl.close(ssock)
    end

    accept_loop(lsock)
  end
end
