defmodule AlterneraProxy.Proxy.SecureIngressCertPathsTest do
  @moduledoc """
  T045 (029 amendment 4) — endpoint-identity resolution order in
  `AlterneraProxy.Proxy.SecureIngress`:

    1. operator-configured `SECURE_INGRESS_CERTFILE/KEYFILE` paths ALWAYS win
    2. else the in-app generated certificate's materialized files
    3. else nil (TLS off)

  The generated branch must be a pure filesystem check
  (`local_paths_if_materialized/0`) — the accept path is per-connection and
  must stay DB-free (ProxyClientCertStore hot-path rule).

  async: false — the configured branch manipulates the global
  `:secure_ingress` application env.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Proxy.SecureIngress
  alias AlterneraProxy.SSL.EndpointCertificateProvisioner, as: Provisioner

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "secure_ingress_paths_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    Provisioner.put_test_storage_dir(tmp_dir)

    prev = Application.get_env(:alternera_proxy, :secure_ingress)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:alternera_proxy, :secure_ingress)
        val -> Application.put_env(:alternera_proxy, :secure_ingress, val)
      end

      File.rm_rf(tmp_dir)
    end)

    %{tmp_dir: tmp_dir, prev_cfg: prev || []}
  end

  defp put_cfg(prev_cfg, overrides) do
    Application.put_env(:alternera_proxy, :secure_ingress, Keyword.merge(prev_cfg, overrides))
  end

  # Replace a file the way real certificate rotation does: write beside it,
  # then rename over it. Atomic, and it yields a new inode.
  defp rotate!(path, contents) do
    tmp = path <> ".rotating"
    File.write!(tmp, contents)
    File.rename!(tmp, path)
  end

  defp plant_materialized_files!(tmp_dir) do
    endpoint_dir = Path.join(tmp_dir, "endpoint")
    File.mkdir_p!(endpoint_dir)
    certfile = Path.join(endpoint_dir, "endpoint.pem")
    keyfile = Path.join(endpoint_dir, "endpoint-key.pem")
    File.write!(certfile, "cert")
    File.write!(keyfile, "key")
    %{certfile: certfile, keyfile: keyfile}
  end

  test "configured env paths win over materialized generated files", ctx do
    generated = plant_materialized_files!(ctx.tmp_dir)
    put_cfg(ctx.prev_cfg, certfile: "/operator/cert.pem", keyfile: "/operator/key.pem")

    assert SecureIngress.configured_cert_paths() == %{
             certfile: "/operator/cert.pem",
             keyfile: "/operator/key.pem"
           }

    assert SecureIngress.cert_paths() == %{
             certfile: "/operator/cert.pem",
             keyfile: "/operator/key.pem"
           }

    refute SecureIngress.cert_paths() == generated
  end

  test "without configured paths, the materialized generated files are used", ctx do
    put_cfg(ctx.prev_cfg, certfile: nil, keyfile: nil)
    generated = plant_materialized_files!(ctx.tmp_dir)

    assert SecureIngress.configured_cert_paths() == nil
    assert SecureIngress.cert_paths() == generated
  end

  test "half-materialized files (missing key) do not resolve", ctx do
    put_cfg(ctx.prev_cfg, certfile: nil, keyfile: nil)
    %{keyfile: keyfile} = plant_materialized_files!(ctx.tmp_dir)
    File.rm!(keyfile)

    assert SecureIngress.cert_paths() == nil
  end

  test "nothing configured, nothing materialized → nil", ctx do
    put_cfg(ctx.prev_cfg, certfile: nil, keyfile: nil)

    assert SecureIngress.configured_cert_paths() == nil
    assert SecureIngress.cert_paths() == nil
  end

  describe "half-configured operator paths" do
    test "certfile without keyfile does not resolve, and does not silently fall back", ctx do
      generated = plant_materialized_files!(ctx.tmp_dir)
      put_cfg(ctx.prev_cfg, certfile: "/operator/cert.pem", keyfile: nil)

      assert SecureIngress.configured_cert_paths() == nil

      # It still falls back (TLS must not go dark over a typo), but the
      # warning above is what tells the operator their CA cert is NOT the
      # one being served.
      assert SecureIngress.cert_paths() == generated
    end

    test "keyfile without certfile does not resolve", ctx do
      put_cfg(ctx.prev_cfg, certfile: nil, keyfile: "/operator/key.pem")

      assert SecureIngress.configured_cert_paths() == nil
    end

    test "the half-configured case is logged loudly", ctx do
      # config/test.exs pins `level: :none`, so nothing is emitted at all
      # unless the level is raised — for THIS module only. The primary level is
      # global: even with no other test running, every background worker's
      # logs would land in the suite output while it is raised.
      Logger.put_module_level(AlterneraProxy.Proxy.SecureIngress, :warning)

      # persistent_term-throttled to one line a minute per key; clear it so
      # this assertion does not depend on what ran before.
      :persistent_term.erase({SecureIngress, :last_refusal_warn, :half_configured_cert_paths})
      on_exit(fn -> Logger.delete_module_level(AlterneraProxy.Proxy.SecureIngress) end)

      put_cfg(ctx.prev_cfg, certfile: "/operator/cert.pem", keyfile: nil)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert SecureIngress.configured_cert_paths() == nil
        end)

      assert log =~ "SECURE_INGRESS_KEYFILE is not set"
    end
  end

  describe "endpoint_cert_status/0" do
    alias AlterneraProxy.Test.MtlsFixtures

    test "a certificate and its own key are usable", ctx do
      %{certfile: certfile, keyfile: keyfile} = plant_materialized_files!(ctx.tmp_dir)
      client = MtlsFixtures.fixtures().client
      File.write!(certfile, client.cert_pem)
      File.write!(keyfile, client.key_pem_plain)
      put_cfg(ctx.prev_cfg, certfile: nil, keyfile: nil)

      assert SecureIngress.endpoint_cert_status() == :ok
    end

    test "a key belonging to a different certificate is refused", ctx do
      %{certfile: certfile, keyfile: keyfile} = plant_materialized_files!(ctx.tmp_dir)
      # Same shape an operator hits by pointing KEYFILE at the wrong file:
      # both parse, neither matches. Without the pairing check this booted
      # as "TLS enabled" and then failed every handshake at debug level.
      File.write!(certfile, MtlsFixtures.fixtures().client.cert_pem)
      File.write!(keyfile, MtlsFixtures.stranger_client().key_pem)
      put_cfg(ctx.prev_cfg, certfile: nil, keyfile: nil)

      assert {:error, {:endpoint_cert_unreadable, :key_does_not_match_certificate}} =
               SecureIngress.endpoint_cert_status()
    end

    test "the memoised verdict is invalidated when the files are rotated", ctx do
      %{certfile: certfile, keyfile: keyfile} = plant_materialized_files!(ctx.tmp_dir)
      client = MtlsFixtures.fixtures().client
      File.write!(certfile, client.cert_pem)
      File.write!(keyfile, MtlsFixtures.stranger_client().key_pem)
      put_cfg(ctx.prev_cfg, certfile: nil, keyfile: nil)

      assert {:error, _} = SecureIngress.endpoint_cert_status()
      # Second call must come from the cache and agree.
      assert {:error, _} = SecureIngress.endpoint_cert_status()

      # Repairing the pair has to take effect without a restart — the whole
      # risk of memoising a per-connection check. Rotated the way every real
      # rotation does it (write beside, then rename), which is what
      # `EndpointCertificateProvisioner.write_atomic!/3` and the usual
      # certificate tooling both do. An in-place `File.write!` would keep the
      # inode, and these two RSA PEMs are sometimes byte-for-byte the same
      # length — which is precisely the blind spot documented on
      # `cached_validate_cert_files/1`, not something to assert against here.
      rotate!(keyfile, client.key_pem_plain)

      assert SecureIngress.endpoint_cert_status() == :ok
    end

    test "a certfile holding no certificate is refused", ctx do
      %{certfile: certfile, keyfile: keyfile} = plant_materialized_files!(ctx.tmp_dir)
      File.write!(certfile, "not a pem")
      File.write!(keyfile, MtlsFixtures.fixtures().client.key_pem_plain)
      put_cfg(ctx.prev_cfg, certfile: nil, keyfile: nil)

      assert {:error, {:endpoint_cert_unreadable, :certfile_has_no_certificate}} =
               SecureIngress.endpoint_cert_status()
    end

    test "an unparseable key is left for :ssl to judge, not refused here", ctx do
      %{certfile: certfile, keyfile: keyfile} = plant_materialized_files!(ctx.tmp_dir)
      File.write!(certfile, MtlsFixtures.fixtures().client.cert_pem)
      File.write!(keyfile, "-----BEGIN SOMETHING-----\nnope\n-----END SOMETHING-----\n")
      put_cfg(ctx.prev_cfg, certfile: nil, keyfile: nil)

      # Positive proof only: we refuse a key that provably belongs to another
      # certificate, never one we merely failed to understand.
      assert SecureIngress.endpoint_cert_status() == :ok
    end
  end

  test "local_paths_if_materialized/0 is a pure filesystem check (no DB row required)", ctx do
    # Files planted with NO EndpointCertificate row in the sandbox — the
    # per-connection resolution must succeed anyway (DB-free hot path).
    generated = plant_materialized_files!(ctx.tmp_dir)

    assert Provisioner.local_paths_if_materialized() == generated
  end
end
