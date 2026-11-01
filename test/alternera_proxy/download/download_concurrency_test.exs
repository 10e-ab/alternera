defmodule AlterneraProxy.DownloadConcurrencyTest do
  @moduledoc """
  `AlterneraProxy.Observatory.download_refusal/0` (037) — the one rule both the UI
  and the MCP trigger consult before starting a download run.

  A download run and a load run drive the SAME tenant: both reset and
  reconfigure its protocol settings, and a download run mints a credential,
  which rotates away whatever the load run is authenticating with. So a
  download run refuses to start while a load run is live. The reverse guard is
  deliberately absent — changing when a load run may start would change load
  runs' behaviour, which this feature must not do.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Observatory
  alias AlterneraProxy.Observatory.TestRun

  @actor AlterneraProxy.SystemActor.new()

  defp create_run(type, status) do
    run =
      TestRun.create!(
        %{type: type, protocol: "http1", trigger: :manual, git_sha: "abc", git_branch: "main"},
        actor: @actor
      )

    if status == :running do
      TestRun.start!(run.id, %{}, actor: @actor)
    end

    run
  end

  describe "download_refusal/0" do
    test "nothing running means nothing to refuse" do
      assert Observatory.download_refusal() == nil
    end

    test "a running download run refuses another" do
      create_run(:download, :running)

      assert Observatory.download_refusal() =~ "already running"
    end

    test "a pending download run refuses another — queued still counts" do
      create_run(:download, :pending)

      assert Observatory.download_refusal() =~ "already running"
    end

    test "a live load run refuses a download run, and says why" do
      create_run(:load, :running)

      refusal = Observatory.download_refusal()

      assert refusal =~ "load"
      # The operator needs the reason, not just the refusal: both runs drive
      # the same tenant.
      assert refusal =~ "tenant"
    end

    test "a system or conformance run is no obstacle — different tenant" do
      create_run(:system, :running)
      create_run(:conformance, :running)

      assert Observatory.download_refusal() == nil
    end

    test "a finished download run is no obstacle" do
      run = create_run(:download, :running)

      TestRun.complete!(
        run.id,
        %{status: :passed, finished_at: DateTime.utc_now()},
        actor: @actor
      )

      assert Observatory.download_refusal() == nil
    end
  end
end
