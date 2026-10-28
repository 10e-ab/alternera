defmodule AlterneraProxy.SSL.CertificateVerifierPinnedLeafTest do
  @moduledoc """
  A tenant that verifies with its own list can trust an upstream's own
  certificate (a self-signed leaf). That trust is for one host: the one the
  certificate is pinned to, or one its names cover. Taken as an anchor for
  any host, the certificate would let whoever holds its key answer for every
  upstream of the tenant.

  End to end against a local TLS listener that presents the certificate,
  dialed under the options the verifier builds for a hostname.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ReverseProxyTestHelpers
  alias AlterneraProxy.SSL.CertificateVerifier

  setup do
    {:ok, tenant} =
      Tenant.create(
        %{
          name: "Pinned Leaf #{System.unique_integer([:positive])}",
          ssl_verification_mode: :verify_peer_custom_ca,
          ssl_skip_verification_hostnames: []
        },
        authorize?: false
      )

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    cert = ReverseProxyTestHelpers.generate_self_signed_cert("pinned.internal.example")

    dir =
      Path.join(System.tmp_dir!(), "alternera_pinned_leaf_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    certfile = Path.join(dir, "cert.pem")
    keyfile = Path.join(dir, "key.pem")
    File.write!(certfile, cert.cert_pem)
    File.write!(keyfile, cert.key_pem)

    {:ok, lsock} =
      :ssl.listen(0,
        certfile: certfile,
        keyfile: keyfile,
        active: false,
        mode: :binary,
        reuseaddr: true
      )

    {:ok, {_addr, port}} = :ssl.sockname(lsock)
    acceptor = spawn(fn -> accept_loop(lsock) end)

    on_exit(fn ->
      :ssl.close(lsock)
      Process.exit(acceptor, :kill)
      File.rm_rf(dir)
    end)

    %{tenant: tenant, cert: cert, port: port}
  end

  test "a trusted leaf is accepted for a host its names cover", ctx do
    trust!(ctx, nil)
    assert :ok = dial(ctx, "pinned.internal.example")
  end

  test "a trusted leaf is not accepted for another host", ctx do
    trust!(ctx, nil)
    assert {:error, _reason} = dial(ctx, "other.example")
  end

  test "a trusted leaf is accepted for the host it is pinned to, whatever its names", ctx do
    trust!(ctx, "other.example")

    assert :ok = dial(ctx, "other.example")
    assert :ok = dial(ctx, "Other.Example")
    assert {:error, _reason} = dial(ctx, "third.example")
  end

  defp trust!(ctx, pinned_host) do
    attrs = %{
      tenant_id: ctx.tenant.id,
      name: "pinned leaf",
      cert_pem: ctx.cert.cert_pem,
      subject: "CN=pinned.internal.example",
      issuer: "CN=pinned.internal.example",
      valid_from: DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.truncate(:second),
      valid_until: DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second),
      serial_number: "01",
      fingerprint_sha256: ctx.cert.fingerprint_sha256,
      key_type: "ec",
      key_size: 256
    }

    attrs = if pinned_host, do: Map.put(attrs, :pinned_host, pinned_host), else: attrs

    AlterneraProxy.SSL.UpstreamCaCertificate
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  # Dials the listener the way an upstream dial does: the verifier's options
  # for `hostname`, on a connection to the listener's address.
  defp dial(ctx, hostname) do
    {:ok, ssl_opts} =
      CertificateVerifier.get_ssl_options(ctx.tenant.id, hostname, cache_ssl_settings?: false)

    case :ssl.connect({127, 0, 0, 1}, ctx.port, [:binary, {:active, false} | ssl_opts], 5_000) do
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
