defmodule AlterneraProxy.SSL.EndpointCertificateReconciler do
  @moduledoc """
  Keeps THIS node's endpoint certificate files in line with the active
  `AlterneraProxy.SSL.EndpointCertificate` row.

  The row is shared by every node; the files the secure-ingress listener
  serves are not. `EndpointCertificateProvisioner.regenerate/1` and the
  automatic renewal (`AlterneraProxy.Workers.CertificateExpiryChecker`, one
  Oban job for the whole installation) write the new pair only on the node
  they ran on. Nodes share a database, not necessarily a cluster, so nothing
  can announce the rotation to the others — each one has to look for itself.

  Every `interval_ms/0` this process calls
  `EndpointCertificateProvisioner.materialized_paths/0`, which reads the
  active row and rewrites the local files when they are missing or hold
  anything else. A rotation therefore reaches every node within one interval,
  with no restart. The TLS accept path stays a pure filesystem check.

  ## When it runs

  Only where the boot task in `AlterneraProxy.Application` provisions the
  generated certificate — the same three gates, read once at start:
  `:provision_endpoint_cert` is not false (it is in the test config), no
  `SECURE_INGRESS_CERTFILE`/`KEYFILE` pair is configured (an operator's
  certificate is never touched from here; the application reads that in
  `Proxy.SecureIngress` and passes it as `:operator_certificate?`, since `SSL`
  may not name `Proxy`), and `:secure_ingress` is licensed at boot. Otherwise
  `init/1` returns `:ignore`.

  ## Failure handling

  A pass that fails — database unreachable, key not decryptable, disk not
  writable — is logged by the provisioner and retried on the next tick. The
  files already on disk stay as they are, so the listener keeps serving the
  last certificate this node managed to write. A pass that raises or exits is
  logged here and never takes the process down: it sits directly under the
  application supervisor.

  A pass can lose a race with a rotation running on this same node (it read
  the row just before the activation committed and writes just after the
  activation did). The files are then one pass behind, and the next pass
  corrects them.
  """
  use GenServer

  require Logger

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SSL.EndpointCertificateProvisioner

  # Same cadence as the other per-node certificate reloads
  # (`ProxyClientCertStore`, `ClientIdentityStore`).
  @interval_ms 30_000

  @doc "How often a node checks its endpoint certificate files, in milliseconds."
  @spec interval_ms() :: pos_integer()
  def interval_ms, do: @interval_ms

  @doc """
  Options, all for tests: `:name` (default `#{inspect(__MODULE__)}`, `nil` for
  an unregistered process), `:interval_ms`, `:enabled` (bypasses the gates)
  and `:storage_dir` (see
  `EndpointCertificateProvisioner.put_test_storage_dir/1`).
  """
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  def init(opts) do
    if Keyword.get_lazy(opts, :enabled, fn -> enabled?(opts) end) do
      case Keyword.get(opts, :storage_dir) do
        nil -> :ok
        dir -> EndpointCertificateProvisioner.put_test_storage_dir(dir)
      end

      interval = Keyword.get(opts, :interval_ms, @interval_ms)
      schedule(interval)
      {:ok, %{interval: interval}}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:reconcile, %{interval: interval} = state) do
    reconcile()
    schedule(interval)
    {:noreply, state}
  end

  defp reconcile do
    _ = EndpointCertificateProvisioner.materialized_paths()
    :ok
  rescue
    e ->
      Logger.error(
        "[EndpointCertificateReconciler] reconcile raised (will retry): " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      :ok
  catch
    kind, reason ->
      Logger.error(
        "[EndpointCertificateReconciler] reconcile #{kind} (will retry): #{inspect(reason)}"
      )

      :ok
  end

  defp schedule(interval), do: Process.send_after(self(), :reconcile, interval)

  defp enabled?(opts) do
    cfg = Application.get_env(:alternera_proxy, :secure_ingress, [])

    Keyword.get(cfg, :provision_endpoint_cert, true) and
      not Keyword.get(opts, :operator_certificate?, false) and
      Licensing.feature_enabled_at_boot?(:secure_ingress)
  end
end
