defmodule AlterneraWeb.PipelinesLive.OtherPipelinesBurstTest do
  @moduledoc """
  An open editor reads the tenant's other pipelines again a few times for a
  burst of saves elsewhere, not once per save (`PipelinesLive.OtherPipelines`).
  The rest of the editor's reads are in `OtherPipelinesTest`.

  The editor's process is suspended while the saves are made, so their
  notices are all in its mailbox before it notes the first and asks for a
  read `refresh_ms` later: the burst lands within one window however long
  the saves take under a loaded async phase.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.OtherPipelines

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "other-pipelines-burst-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    callee = create_pipeline(tenant, "Callee", [])

    pipeline =
      create_pipeline(tenant, "Edited", [
        %{"id" => "deny", "plugin" => "fail", "settings" => %{"type" => "failed"}},
        %{"id" => "call-it", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
      ])

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp create_pipeline(tenant, name, before) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        host_pattern: "#{System.unique_integer([:positive])}-#{tenant.id}.example.com",
        priority: 50,
        before: before,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  test "a burst of saves is read a few times, not once per save", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "before/0"})
    _ = render(view)

    pid = view.pid
    test_pid = self()
    handler = "other-pipelines-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == pid and metadata[:source] == "pipelines",
          do: send(test_pid, {:read, handler})
      end,
      nil
    )

    try do
      :sys.suspend(pid)

      try do
        for n <- 1..20, do: create_pipeline(tenant, "Burst #{n}", [])
      after
        :sys.resume(pid)
      end

      # The read the burst asked for, then any other within two windows.
      assert_receive {:read, ^handler}, 5_000
      _ = render(view)

      reads = count(handler, 1, OtherPipelines.refresh_ms() * 2)
      assert reads <= 3, "the step editor read the pipelines #{reads} times for 20 saves"
    after
      :telemetry.detach(handler)
    end
  end

  defp count(handler, n, quiet_ms) do
    receive do
      {:read, ^handler} -> count(handler, n + 1, quiet_ms)
    after
      quiet_ms -> n
    end
  end
end
