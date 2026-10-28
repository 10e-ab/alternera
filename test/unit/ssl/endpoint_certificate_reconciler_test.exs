defmodule AlterneraProxy.SSL.EndpointCertificateReconcilerTest do
  @moduledoc """
  `AlterneraProxy.SSL.EndpointCertificateReconciler` — the per-node process
  that brings a node's endpoint certificate files back in line with the
  active row after another node rotated it.

  "Another node" is a second storage directory: the provisioner's test
  storage dir is process-scoped, so the test process plays the node that
  rotates and the reconciler process the node that has to catch up.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.SSL.EndpointCertificateProvisioner, as: Provisioner
  alias AlterneraProxy.SSL.EndpointCertificateReconciler, as: Reconciler
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    base =
      Path.join(System.tmp_dir!(), "endpoint_reconciler_#{System.unique_integer([:positive])}")

    this_node = Path.join(base, "this_node")
    other_node = Path.join(base, "other_node")
    File.mkdir_p!(this_node)
    File.mkdir_p!(other_node)
    on_exit(fn -> File.rm_rf(base) end)

    %{this_node: this_node, other_node: other_node}
  end

  defp start_reconciler(storage_dir) do
    pid =
      start_supervised!(
        {Reconciler, name: nil, enabled: true, interval_ms: 20, storage_dir: storage_dir}
      )

    Sandbox.allow(AlterneraProxy.Repo, self(), pid)
    pid
  end

  defp certfile(dir), do: Path.join([dir, "endpoint", "endpoint.pem"])

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        :ok

      attempts == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(20)
        wait_until(fun, attempts - 1)
    end
  end

  test "a certificate rotated on another node reaches this node's files without a restart",
       ctx do
    # This node provisions and holds the original pair.
    Provisioner.put_test_storage_dir(ctx.this_node)
    assert {:ok, original} = Provisioner.ensure_provisioned(hostnames: ["localhost"])
    assert File.read!(certfile(ctx.this_node)) == original.cert_pem

    # The other node rotates: the shared row changes, only ITS files do.
    Provisioner.put_test_storage_dir(ctx.other_node)
    assert {:ok, rotated} = Provisioner.regenerate(hostnames: ["localhost"])
    assert File.read!(certfile(ctx.this_node)) == original.cert_pem

    start_reconciler(ctx.this_node)

    wait_until(fn -> File.read!(certfile(ctx.this_node)) == rotated.cert_pem end)
  end

  test "materialises the active row on a node that has no files yet", ctx do
    Provisioner.put_test_storage_dir(ctx.other_node)
    assert {:ok, cert} = Provisioner.ensure_provisioned(hostnames: ["localhost"])
    refute File.exists?(certfile(ctx.this_node))

    start_reconciler(ctx.this_node)

    wait_until(fn -> File.read(certfile(ctx.this_node)) == {:ok, cert.cert_pem} end)
  end

  test "survives a pass with no active certificate and keeps ticking", ctx do
    pid = start_reconciler(ctx.this_node)

    Process.sleep(60)
    assert Process.alive?(pid)
    refute File.exists?(certfile(ctx.this_node))

    Provisioner.put_test_storage_dir(ctx.other_node)
    assert {:ok, cert} = Provisioner.ensure_provisioned(hostnames: ["localhost"])

    wait_until(fn -> File.read(certfile(ctx.this_node)) == {:ok, cert.cert_pem} end)
  end

  test "is not started where the installation does not provision its own certificate" do
    # config/test.exs sets `provision_endpoint_cert: false`, the first of the
    # three gates — so the application's own child ignored itself at boot,
    # and so does one started with the real gates.
    assert Process.whereis(Reconciler) == nil
    assert :ignore = Reconciler.start_link(name: nil)
  end
end
