defmodule AlterneraProxy.Proxy.CertificateErrorRecorderTest do
  @moduledoc """
  Covers the instance attribution stamped by CertificateErrorRecorder.

  The recorder writes with `TrafficRepo.insert_all`, which bypasses Ash
  entirely — so the resource's `default &InstanceIdentity.id/0` never runs and
  the recorder has to stamp the column itself. These tests exist to catch a
  regression where that stamp is dropped and the rows silently lose their
  attribution.

  Uses async: true for the same reason as ConnectionRecorderTest: the tenant is
  pre-created in test_helper.exs and `certificate_errors` has a default
  partition, so no DDL is needed here.
  """
  use AlterneraProxy.DataCase, async: true

  # The recorder writes via TrafficRepo; read the rows back through the same
  # repo so both sides share one sandbox connection.
  @moduletag :use_traffic_repo

  import Ecto.Query

  alias AlterneraProxy.InstanceIdentity
  alias AlterneraProxy.Proxy.CertificateErrorRecorder
  alias AlterneraProxy.TrafficRepo

  setup do
    tenant_id = Application.fetch_env!(:alternera_proxy, :connection_recorder_test_tenant_id)
    %{tenant_id: tenant_id}
  end

  defp base_attrs(tenant_id) do
    %{
      tenant_id: tenant_id,
      host: "api.example.com",
      port: 443,
      error_direction: :upstream,
      error_type: :unknown_ca,
      error_message: "Certificate verification failed",
      occurred_at: DateTime.utc_now()
    }
  end

  defp get_instance_id(id) do
    from(e in "certificate_errors",
      where: e.id == type(^id, :binary_id),
      select: e.instance_id
    )
    |> TrafficRepo.one()
  end

  describe "instance attribution" do
    test "stamps the recording instance on the inserted row", %{tenant_id: tenant_id} do
      assert {:ok, id} = CertificateErrorRecorder.create(base_attrs(tenant_id))
      assert get_instance_id(id) == InstanceIdentity.id()
    end

    test "stamps rows that carry no connection link", %{tenant_id: tenant_id} do
      # The secure-ingress client-cert refusal records before any
      # inbound_connections row exists, so instance_id is the only
      # attribution such a row will ever have.
      attrs =
        tenant_id
        |> base_attrs()
        |> Map.merge(%{
          error_direction: :client_handshake,
          error_type: :alert_unknown_ca,
          inbound_connection_id: nil
        })

      assert {:ok, id} = CertificateErrorRecorder.create(attrs)
      assert get_instance_id(id) == InstanceIdentity.id()
    end

    test "ignores a caller-supplied instance_id", %{tenant_id: tenant_id} do
      attrs = Map.put(base_attrs(tenant_id), :instance_id, "someone-elses-node@10.0.0.9")

      assert {:ok, id} = CertificateErrorRecorder.create(attrs)
      assert get_instance_id(id) == InstanceIdentity.id()
    end

    test "build_error_map/2 carries the same attribution as the row", %{tenant_id: tenant_id} do
      map = CertificateErrorRecorder.build_error_map(base_attrs(tenant_id), Uniq.UUID.uuid7())

      assert map.instance_id == InstanceIdentity.id()
    end
  end

  describe "create_async/2" do
    test "records off the caller's process", %{tenant_id: tenant_id} do
      # The codec and connection call sites (H2HolderCodec, H1PoolForwarder,
      # WebSocketUpgrade, SecureIngress) record a handshake failure while a
      # client waits on that very process. The retries are worth having; the
      # ~1.6s of sleeps they can cost on the way are not, and on an H2
      # connection they would stall every other stream on it too.
      host = "async-#{System.unique_integer([:positive])}.example.com"
      attrs = Map.put(base_attrs(tenant_id), :host, host)

      assert {:ok, pid} = CertificateErrorRecorder.create_async(attrs)
      refute pid == self()

      # Await the writer instead of sleeping a guess at how long it needs.
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000

      assert count_for_host(host) == 1
    end
  end

  defp count_for_host(host) do
    from(e in "certificate_errors", where: e.host == ^host, select: count())
    |> TrafficRepo.one()
  end
end
