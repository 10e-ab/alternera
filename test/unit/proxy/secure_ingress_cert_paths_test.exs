defmodule ReactiveProxy.Proxy.SecureIngressCertPathsTest do
  @moduledoc """
  T045 (029 amendment 4) — endpoint-identity resolution order in
  `ReactiveProxy.Proxy.SecureIngress`:

    1. operator-configured `SECURE_INGRESS_CERTFILE/KEYFILE` paths ALWAYS win
    2. else the in-app generated certificate's materialized files
    3. else nil (TLS off)

  The generated branch must be a pure filesystem check
  (`local_paths_if_materialized/0`) — the accept path is per-connection and
  must stay DB-free (ProxyClientCertStore hot-path rule).

  async: false — the configured branch manipulates the global
  `:secure_ingress` application env.
  """
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Proxy.SecureIngress
  alias ReactiveProxy.SSL.EndpointCertificateProvisioner, as: Provisioner

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "secure_ingress_paths_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    Provisioner.put_test_storage_dir(tmp_dir)

    prev = Application.get_env(:reactive_proxy, :secure_ingress)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:reactive_proxy, :secure_ingress)
        val -> Application.put_env(:reactive_proxy, :secure_ingress, val)
      end

      File.rm_rf(tmp_dir)
    end)

    %{tmp_dir: tmp_dir, prev_cfg: prev || []}
  end

  defp put_cfg(prev_cfg, overrides) do
    Application.put_env(:reactive_proxy, :secure_ingress, Keyword.merge(prev_cfg, overrides))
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

  test "local_paths_if_materialized/0 is a pure filesystem check (no DB row required)", ctx do
    # Files planted with NO EndpointCertificate row in the sandbox — the
    # per-connection resolution must succeed anyway (DB-free hot path).
    generated = plant_materialized_files!(ctx.tmp_dir)

    assert Provisioner.local_paths_if_materialized() == generated
  end
end
