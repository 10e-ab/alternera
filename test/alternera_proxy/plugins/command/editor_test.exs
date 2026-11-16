defmodule AlterneraProxy.Plugins.Command.EditorTest do
  @moduledoc """
  The Command step editor (`Plugins.Command.Editor`, on
  `PluginHosts.StepEditor`) with a running command host: the Camel
  package's `plugin_host` started as a plain program with its debug
  operations, which declare their inputs in the catalogue. A Command step
  has no destinations, so a listed input is a field and a row matches it
  by name.

  async: false — the hosts are the application environment's.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.Plugins.Camel.HostSpec
  alias AlterneraProxy.Plugins.Command

  @card "pipeline-step-before-0"
  @root Path.expand("../../../../packages/alternera_plugin_camel/plugin_host", __DIR__)

  if not HostSpec.built?(@root) do
    @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"
  end

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  setup %{conn: conn, tmp_dir: tmp_dir} do
    previous = Application.fetch_env(:alternera_plugin_command, :hosts)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:alternera_plugin_command, :hosts, value)
        :error -> Application.delete_env(:alternera_plugin_command, :hosts)
      end
    end)

    tenant = create_tenant(%{name: "Command Editor #{System.unique_integer([:positive])}"})

    java =
      HostSpec.spec(
        root: @root,
        routes: ["file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"],
        debug_ops: true
      )

    entry = %{
      name: "tools",
      pool: %{min: 1, max: 1},
      executable: java.executable,
      args: java.args,
      cd: @root,
      log_path: Path.join(tmp_dir, "host.log"),
      tenant: tenant.slug,
      reload: true
    }

    Application.put_env(:alternera_plugin_command, :hosts, [entry])
    start_supervised!(PluginHosts.pool_child(Command, entry, tenant.id))
    assert ready?(System.monotonic_time(:millisecond) + 60_000)

    user =
      create_user(%{
        email: "command_editor_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp ready?(deadline) do
    cond do
      match?({:ok, [%{status: :ready}]}, CamelHostRun.status(Command, "tools")) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(25)
        ready?(deadline)
    end
  end

  defp create_pipeline(tenant, settings) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Cmd #{System.unique_integer([:positive])}",
        host_pattern: "cmd.example.com",
        priority: 50,
        before: [%{"id" => "cmd", "plugin" => "command", "settings" => settings}],
        implementation: [%{"id" => "next", "type" => "continue"}],
        after: []
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp request_steps(pipeline, tenant) do
    Pipeline
    |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
    |> Flow.split()
    |> Map.fetch!(:request)
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  test "an operation's declared inputs are listed with their descriptions, and Add adds a row",
       %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        "host" => "tools",
        "operation" => "debug.sleep",
        "inputs" => [%{"name" => "secs", "value" => "1"}]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@card}-listed", "The operation takes:")
    assert has_element?(view, "##{@card}-listed-0", "Milliseconds to sleep")
    # No destinations: no Field word, and not read from expressions.
    refute has_element?(view, "##{@card}-listed-0", "Field")
    refute has_element?(view, "##{@card}-listed-note")

    assert has_element?(
             view,
             "##{@card}-input-0-listed",
             "The operation does not list this input."
           )

    view |> element("##{@card}-listed-0-add") |> render_click()
    assert has_element?(view, "##{@card}-listed-0[data-status='sent']")
    refute has_element?(view, "##{@card}-input-1-as")

    save(view, pipeline)

    assert [%{"settings" => settings}] = request_steps(pipeline, tenant)

    assert settings["inputs"] == [
             %{"name" => "secs", "value" => "1"},
             %{"name" => "ms", "value" => ""}
           ]
  end

  test "an operation that declares no inputs lists nothing, and a route lists what it reads",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{"host" => "tools", "operation" => "debug.pid"})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "##{@card}-listed")

    view
    |> element("##{@card}-operation")
    |> render_change(%{"_target" => ["#{@card}-operation"], "#{@card}-operation" => "tag"})

    # The host reads its routes; a Command step sends only fields, so the
    # route's header and property are not listed.
    assert has_element?(view, "##{@card}-listed", "The operation's expressions read:")
    assert has_element?(view, "##{@card}-listed-0", "name")
    refute has_element?(view, "##{@card}-listed-1")
  end

  test "Reload restarts the host's members, and Try calls an operation", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, %{
        "host" => "tools",
        "operation" => "greet",
        "inputs" => [%{"name" => "name", "value" => "Ada"}]
      })

    {:ok, [%{os_pid: before}]} = CamelHostRun.status(Command, "tools")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("#pipeline-step-before-0-reload") |> render_click()
    render_async(view, 60_000)

    assert has_element?(view, "#pipeline-step-before-0-reload-status[data-outcome='ok']")
    assert {:ok, [%{status: :ready, os_pid: later}]} = CamelHostRun.status(Command, "tools")
    assert later != before

    view |> element("#pipeline-step-before-0-try-toggle") |> render_click()
    view |> element("#pipeline-step-before-0-try-run") |> render_click()
    render_async(view, 30_000)

    assert has_element?(view, "#pipeline-step-before-0-try-result-body", "Hello Ada")
  end
end
