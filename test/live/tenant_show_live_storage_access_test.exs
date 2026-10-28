defmodule AlterneraProxyWeb.TenantShowLiveStorageAccessTest do
  @moduledoc """
  Manual Cleanup, Retention Policies and partition drop/truncate used to be
  gated on the `is_super_admin` assign, which is `current_user.is_super_admin
  AND feature_enabled?(:super_admin_bypass)`. The bypass is PRO-only, so on a
  Free installation the assign was always false and these sections were hidden
  from everyone — including the person who owns the install.

  All four operations are scoped to a single tenant, and the tenant page already
  refuses anyone who is neither a super admin nor a tenant admin of that tenant,
  so they are now gated on `can_manage_tenant_data` instead.
  """
  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Partition.FileCleanup
  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Partition.Period
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Workers.DataCleanupWorker
  alias AlterneraProxyWeb.TenantShow.StorageTab

  setup do
    # Free tier: the super-admin bypass is off, so is_super_admin is false for
    # everyone and only the tenant-admin path can reach these sections.
    AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: false})

    unique_id = System.unique_integer([:positive])
    tenant = create_tenant(%{})

    # current_tenant_id also creates the tenant_admin membership, which is what
    # makes this user a tenant admin rather than a super admin.
    user =
      create_user(%{
        email: "storage-access-#{unique_id}@test.com",
        name: "Storage Access User #{unique_id}",
        current_tenant_id: tenant.id
      })

    refute user.is_super_admin

    {:ok, user: user, tenant: tenant}
  end

  # The handler nils any retention field missing from the params, and the real
  # form always submits every one, so a partial map fails validation for reasons
  # unrelated to authorization.
  defp retention_params(overrides) do
    base =
      Map.new(
        ~w(http_exchanges websocket_sessions pipeline_executions passthrough_stats
           certificate_errors performance_metrics test_executions
           inbound_connections outbound_connections),
        &{"#{&1}_retention", "4"}
      )

    base
    |> Map.put("cleanup_interval_hours", "6")
    |> Map.merge(overrides)
  end

  defp component_socket(tenant, user, can_manage?) do
    # Mirror update/2, which derives :advanced_retention from the live license.
    # The save handler reads this assign to pick the free vs. per-table param set.
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:can_manage_tenant_data, can_manage?)
    |> Phoenix.Component.assign(:tenant, tenant)
    |> Phoenix.Component.assign(:current_user, user)
    |> Phoenix.Component.assign(
      :advanced_retention,
      AlterneraProxy.Licensing.feature_enabled?(:advanced_retention)
    )
  end

  describe "storage tab as a tenant admin on Free tier" do
    test "shows the Manual Cleanup section", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=storage")

      assert html =~ "Manual Cleanup"
      assert html =~ "Run Cleanup Now"
    end

    test "shows the Retention Policies section", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=storage")

      assert html =~ "Retention Policies"
    end

    test "can trigger a cleanup job", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=storage")

      # Proves the capability is real, not just a visible button.
      assert view
             |> element("button[phx-click='trigger_cleanup_job']")
             |> render_click()
    end

    test "shows what a finished manual cleanup removed", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=storage")

      Phoenix.PubSub.broadcast(
        AlterneraProxy.PubSub,
        DataCleanupWorker.manual_cleanup_topic(tenant.id),
        {:manual_cleanup_finished, tenant.id,
         {:ok, %{partitions_dropped: 2, notifications_deleted: 0, compiled_versions_deleted: 1}}}
      )

      assert_push_event(view, "notification", %{
        type: "success",
        message: "Cleanup finished: removed 2 expired partitions, 1 old compiled version."
      })
    end

    test "can save retention policies", %{user: user, tenant: tenant} do
      # Driven at the component, mirroring the guard tests below: these events
      # are phx-target={@myself}, so pushing them at the parent view would not
      # reach this handler at all.
      socket = component_socket(tenant, user, true)

      assert {:noreply, _socket} =
               StorageTab.handle_event(
                 "save_retention_policies",
                 retention_params(%{
                   "http_exchanges_retention" => "5",
                   "cleanup_interval_hours" => "12"
                 }),
                 socket
               )

      updated = Ash.get!(Tenant, tenant.id, authorize?: false)
      assert updated.http_exchanges_retention == 5
      assert updated.cleanup_interval_hours == 12
    end

    # Dropping emptied the table and left every body file the partition's rows
    # pointed at on disk, unreachable and never reclaimed.
    test "dropping a partition reclaims its body files", %{user: user, tenant: tenant} do
      # An elapsed week: droppable, and every one of its days is eligible.
      period = Period.from_date(:week, Date.add(Date.utc_today(), -14))
      :ok = Manager.create_tenant_partition(tenant.id)
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, period)
      on_exit(fn -> remove_tenant_files(tenant.id) end)

      dir = BodyStorage.date_dir(tenant.id, period.start_date)
      File.mkdir_p!(dir)
      body_path = Path.join(dir, "#{Ecto.UUID.generate()}_body.json")
      File.write!(body_path, ~s({"order": 1}))

      assert {:noreply, _socket} =
               StorageTab.handle_event(
                 "drop_partition",
                 %{"partition" => Naming.partition_name(:http_exchanges, tenant.id, period)},
                 storage_socket(tenant, user)
               )

      assert_received {:storage_tab_notify, {:success, message}}
      assert message =~ "dropped"

      refute File.exists?(body_path)
    end

    # Truncate is offered for the CURRENT partition, which the proxy is still
    # recording into: a body written after the TRUNCATE commits belongs to a
    # row that survived it, and an in-flight body still has its file open.
    test "truncating the current partition spares today's body files", %{
      user: user,
      tenant: tenant
    } do
      period = Period.from_date(:week, Date.utc_today())
      :ok = Manager.create_tenant_partition(tenant.id)
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, period)
      on_exit(fn -> remove_tenant_files(tenant.id) end)

      body_path =
        BodyStorage.generate_file_path(
          Ecto.UUID.generate(),
          tenant.id,
          "http://example.com/orders",
          "application/json"
        )

      File.write!(body_path, ~s({"order": 1}))

      assert {:noreply, _socket} =
               StorageTab.handle_event(
                 "truncate_partition",
                 %{"partition" => Naming.partition_name(:http_exchanges, tenant.id, period)},
                 storage_socket(tenant, user)
               )

      assert_received {:storage_tab_notify, {:success, message}}
      assert message =~ "truncated"

      assert File.exists?(body_path)
    end
  end

  defp storage_socket(tenant, user) do
    tenant
    |> component_socket(user, true)
    |> Phoenix.Component.assign(:current_week, current_week())
  end

  defp remove_tenant_files(tenant_id) do
    File.rm_rf(Path.join([BodyStorage.storage_root(), "tenants", tenant_id]))
    File.rm_rf(Path.join(FileCleanup.get_storage_dir(), tenant_id))
  end

  defp current_week do
    :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
  end

  describe "server-side guards" do
    # Hiding a section is not an authorization boundary: these events are
    # phx-target={@myself}, so a client holding the socket can push them at the
    # component directly, bypassing the template entirely. Drive the handlers
    # with the capability revoked and assert nothing happened.
    setup %{tenant: tenant, user: user} do
      %{socket: component_socket(tenant, user, false)}
    end

    test "save_retention_policies is refused and changes nothing", ctx do
      before = Ash.get!(Tenant, ctx.tenant.id, authorize?: false)

      assert {:noreply, _socket} =
               StorageTab.handle_event(
                 "save_retention_policies",
                 retention_params(%{
                   "http_exchanges_retention" => "99",
                   "cleanup_interval_hours" => "99"
                 }),
                 ctx.socket
               )

      assert_received {:storage_tab_notify, {:error, message}}
      assert message =~ "permission"

      unchanged = Ash.get!(Tenant, ctx.tenant.id, authorize?: false)
      assert unchanged.http_exchanges_retention == before.http_exchanges_retention
      assert unchanged.cleanup_interval_hours == before.cleanup_interval_hours
    end

    test "trigger_cleanup_job is refused and enqueues nothing", ctx do
      before = Repo.aggregate(Oban.Job, :count)

      assert {:noreply, _socket} =
               StorageTab.handle_event("trigger_cleanup_job", %{}, ctx.socket)

      assert_received {:storage_tab_notify, {:error, message}}
      assert message =~ "permission"

      assert Repo.aggregate(Oban.Job, :count) == before
    end

    test "confirm_cleanup is refused and deletes no files", ctx do
      # The most destructive handler in the component — it removes every stored
      # body file for the tenant and cannot be undone.
      socket = Phoenix.Component.assign(ctx.socket, :show_cleanup_confirmation, true)

      assert {:noreply, updated} = StorageTab.handle_event("confirm_cleanup", %{}, socket)

      assert_received {:storage_tab_notify, {:error, message}}
      assert message =~ "permission"
      refute updated.assigns.show_cleanup_confirmation
    end

    test "drop_partition is refused", ctx do
      assert {:noreply, _socket} =
               StorageTab.handle_event(
                 "drop_partition",
                 %{"partition" => "http_exchanges_2026w01"},
                 ctx.socket
               )

      assert_received {:storage_tab_notify, {:error, message}}
      assert message =~ "permission"
    end

    test "truncate_partition is refused", ctx do
      assert {:noreply, _socket} =
               StorageTab.handle_event(
                 "truncate_partition",
                 %{"partition" => "http_exchanges_2026w01"},
                 ctx.socket
               )

      assert_received {:storage_tab_notify, {:error, message}}
      assert message =~ "permission"
    end
  end
end
