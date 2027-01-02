defmodule Alternera.Application.AfterStart do
  @moduledoc """
  What a node does once its supervision tree is up: it clears away what its
  last run left, and sees to what should be there. All of it writes to the
  database, so a node that started without one does it when that is back
  (`Alternera.Application.WithoutDatabase`).
  """

  require Logger

  alias Alternera.Accounts.ClientKeyRekey
  alias Alternera.Accounts.SigningSecretCheck
  alias Alternera.Observatory.LocalTargetSeeder
  alias Alternera.Observatory.TestRun, as: ObservatoryTestRun
  alias Alternera.Pipelines.EnvironmentCompiles
  alias Alternera.Pipelines.ExchangeCopyRefresh
  alias Alternera.Proxy.SecureIngress
  alias Alternera.Proxy.WebSocketSessionCleanup
  alias Alternera.SSL.EndpointCertificateProvisioner

  @doc "`boot_time` is from before the supervision tree started: what was running then is this node's last run's."
  @spec run(DateTime.t()) :: :ok
  def run(boot_time) do
    # A short TOKEN_SIGNING_SECRET is reported, not refused (yet).
    Task.start(fn -> SigningSecretCheck.run() end)

    # Clean up stale WebSocket sessions from THIS instance's previous run.
    # Scoped to our own instance_id so, in a multi-instance deployment,
    # booting here never closes another instance's live sessions. Dead
    # instances' sessions are reaped by the cluster-wide OrphanSweepWorker.
    Task.start(fn ->
      # Whatever is open from before the boot is the last run's. This run may
      # have sessions already, when it started without the database.
      # `:retention_horizon`, not the default one-interval window: this
      # pass is the ONLY thing that closes sessions our own previous run
      # left open (OrphanSweepWorker covers dead and NULL instances), and
      # a long-lived WebSocket can easily have started further back than
      # one interval. Anything it skips stays "connected" forever.
      WebSocketSessionCleanup.cleanup_stale_sessions(
        stale_before: boot_time,
        lookback: :retention_horizon,
        instance_id: Alternera.InstanceIdentity.id()
      )
    end)

    # Promptly fail THIS instance's own runs left unfinished by the
    # restart (instance-scoped, so it never touches runs executing on
    # another instance). A :pending run whose job is still to come, as
    # after RestartWorker's own halt, is spared. Dead-instance runs are
    # handled by OrphanSweepWorker.
    Task.start(fn ->
      ObservatoryTestRun.fail_own_orphaned_runs(boot_time)
    end)

    # Resource-package records whose tenant is gone (spec 069).
    queue_resource_sweep()

    # Copies of connected exchanges taken before copies held all a
    # preview reads, taken again while the exchanges are stored
    # (`Pipelines.ExchangeCopyRefresh`). Off in test.exs: a boot-time
    # Task would write outside the ExUnit sandbox.
    if Application.get_env(:alternera, :refresh_exchange_copies_on_boot, true) do
      Task.start(fn -> ExchangeCopyRefresh.run() end)
    end

    rekey_client_keys()

    recover_environment_compiles()

    # Ensure the "local" Observatory target exists (027). Idempotent —
    # never overwrites an existing local target. Only when Observatory is
    # enabled, so plain deployments don't touch the table at every boot.
    # test.exs disables the boot seed (:observatory_seed_local_target) —
    # a boot-time Task would commit OUTSIDE the ExUnit sandbox and leak a
    # row into the test DB; tests call the seeder explicitly instead.
    if Alternera.Features.observatory_enabled?() and
         Application.get_env(:alternera, :observatory_seed_local_target, true) do
      Task.start(fn ->
        LocalTargetSeeder.seed()
      end)
    end

    # Ensure the secure forward-proxy listener has an endpoint TLS
    # identity (feature 029, amendment 4). Idempotent — no-op once an
    # active EndpointCertificate row exists. Skipped when:
    #   * :provision_endpoint_cert is explicitly false (test.exs — a
    #     boot-time Task would commit OUTSIDE the ExUnit sandbox and
    #     leak a row into the test DB, same rationale as the
    #     Observatory seed above; EndpointCertificateProvisioner tests
    #     call ensure_provisioned/1 directly instead)
    #   * the operator already provisioned SECURE_INGRESS_CERTFILE/
    #     KEYFILE — env-provisioned material always wins
    #   * :secure_ingress is not licensed at boot
    secure_ingress_cfg = Application.get_env(:alternera, :secure_ingress, [])

    if Keyword.get(secure_ingress_cfg, :provision_endpoint_cert, true) and
         SecureIngress.configured_cert_paths() == nil and
         Alternera.Licensing.feature_enabled_at_boot?(:secure_ingress) do
      Task.start(fn ->
        EndpointCertificateProvisioner.ensure_provisioned()
        # Also covers "active row exists but this node's files are gone"
        # (fresh node, wiped data dir) and "the files are a certificate
        # another node has since replaced": re-materializes from the DB
        # so the listener's per-connection file check serves the active
        # row. EndpointCertificateReconciler repeats this periodically.
        _ = EndpointCertificateProvisioner.materialized_paths()
      end)
    end

    start_observatory_instance_queue()
    :ok
  end

  # Starts this instance's private Observatory run-execution queue — see
  # `Observatory.instance_queue/0` for the pinning and
  # `Observatory.instance_queue_limit/0` for why its concurrency is NOT 1. `local_only: true` because the default
  # start_queue propagates to every Oban instance on the shared database,
  # which is exactly what pinning must avoid. Skipped under Oban's testing
  # modes, which run no queues at all.
  defp start_observatory_instance_queue do
    if Oban.config().testing == :disabled do
      case Oban.start_queue(
             queue: Alternera.Observatory.instance_queue(),
             limit: Alternera.Observatory.instance_queue_limit(),
             local_only: true
           ) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error(
            "Failed to start the Observatory instance queue — run pinning is broken " <>
              "on this instance until restart: #{inspect(reason)}"
          )
      end
    end
  end

  # Client keys' hashes from before the server key was used, or under a
  # replaced one. Off in test.exs: a boot-time Task would write outside the
  # ExUnit sandbox.
  defp rekey_client_keys do
    if Application.get_env(:alternera, :rekey_client_keys_on_boot, true),
      do: Task.start(fn -> ClientKeyRekey.run() end)
  end

  # The cron runs the sweep daily; once at boot catches a cleanup that failed
  # while this node was down. Only with a running resource repo, which the
  # licence decides at boot. Off in test.exs: it would write outside the
  # sandbox.
  # Environment sets whose compile was left undone: by a stop during it, a
  # licence added since, or an upgrade that changed what a compiled module
  # must match (`Pipelines.EnvironmentCompiles`). Off in test.exs with the
  # compiles themselves: a boot-time Task would write outside the sandbox.
  defp recover_environment_compiles do
    if EnvironmentCompiles.background?() do
      Task.start(fn -> EnvironmentCompiles.recover_all() end)
    end
  end

  defp queue_resource_sweep do
    alias Alternera.Resources.TenantCleanup
    alias Alternera.Resources.TenantSweeper

    if Application.get_env(:alternera, :sweep_resource_tenants_on_boot, true) and
         Alternera.Resources.Registry.all() != [] and
         TenantCleanup.repo_running?() do
      Task.start(fn ->
        case Oban.insert(TenantSweeper.new(%{})) do
          {:ok, _job} ->
            :ok

          {:error, reason} ->
            Logger.error("Could not queue the boot-time resource sweep: #{inspect(reason)}")
        end
      end)
    end
  end
end
