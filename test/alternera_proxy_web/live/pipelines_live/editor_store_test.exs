defmodule AlterneraProxyWeb.PipelinesLive.EditorStoreTest do
  @moduledoc """
  The Store step editor (spec 062, T026): Operation, Store and Key, then
  the fields of the operation (get: Default; put: Value or From, TTL,
  Only if absent; update: Mode with Value, By, Create if missing and
  Initial; delete: nothing; invalidate: Cache and Inputs, no store or
  key) and the To list of the plugin's outputs. A
  switch of operation drops the settings the new one does not take.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Store Tenant #{System.unique_integer([:positive])}"})
    user = create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Main #{System.unique_integer([:positive])}",
          host_pattern: "main.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  @card "pipeline-step-before-0"

  defp add_step(view) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "store"}
    })
  end

  defp request_steps(ctx) do
    Pipeline
    |> Ash.get!(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
    |> Flow.split()
    |> Map.fetch!(:request)
  end

  defp set(view, field, value) do
    name = "#{@card}-#{field}"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => value})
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

  test "a get with a default and a To row is saved and reloads", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view)

    assert has_element?(view, "[data-step-editor=store]")
    assert has_element?(view, "##{@card}-operation option[selected][value='get']")
    refute has_element?(view, "##{@card}-value")

    set(view, "store", "tokens")
    set(view, "key", "${path}")
    set(view, "default", "none")
    view |> element("##{@card}-to-add") |> render_click()
    assert has_element?(view, "##{@card}-to-0[data-output='value']")

    save(view, ctx.pipeline)

    assert [%{"plugin" => "store", "settings" => settings}] = request_steps(ctx)

    assert settings == %{
             "operation" => "get",
             "store" => "tokens",
             "key" => "${path}",
             "default" => "none",
             "targets" => [%{"output" => "value", "to" => %{"in" => "vars", "name" => "value"}}]
           }

    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@card}-store[value='tokens']")
    assert has_element?(view, "##{@card}-default[value='none']")
  end

  test "a refused To row shows at its row, not in the step's error box", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view)

    set(view, "store", "tokens")
    set(view, "key", "k")
    view |> element("##{@card}-to-add") |> render_click()
    view |> element("##{@card}-to-add") |> render_click()
    set(view, "to-1-loc-target-address", "value")

    save(view, ctx.pipeline)

    # Store words it `Store: To row 2 (…): …`, a prefix no list names.
    assert has_element?(view, "##{@card}-to-1-error", "Writes where row 1 writes")
    refute has_element?(view, "##{@card}-to-0-error")
    refute has_element?(view, "##{@card}-errors", "To row")
    assert request_steps(ctx) == []
  end

  test "a put with a JSON value, TTL and only if absent", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view)

    set(view, "store", "seen")
    set(view, "key", "k")
    set(view, "default", "dropped by the switch")
    set(view, "operation", "put")

    refute has_element?(view, "##{@card}-default")
    assert has_element?(view, "##{@card}-value")
    assert has_element?(view, "##{@card}-if-absent")

    set(view, "value-as", "json")
    set(view, "value", "{not json")
    assert has_element?(view, "##{@card}-value-error", "not JSON")

    set(view, "value", ~s({"seen": true, "n": 2}))
    refute has_element?(view, "##{@card}-value-error")

    set(view, "ttl", "60")
    set(view, "if-absent", "true")

    save(view, ctx.pipeline)

    assert [%{"settings" => settings}] = request_steps(ctx)

    assert settings == %{
             "operation" => "put",
             "store" => "seen",
             "key" => "k",
             "value" => %{"seen" => true, "n" => 2},
             "ttl" => 60,
             "if_absent" => true
           }
  end

  test "an update increment with create if missing", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view)

    set(view, "store", "counters")
    set(view, "key", "hits")
    set(view, "operation", "update")

    assert has_element?(view, "##{@card}-mode option[selected][value='replace']")
    assert has_element?(view, "##{@card}-value")

    set(view, "mode", "increment")
    refute has_element?(view, "##{@card}-value")
    assert has_element?(view, "##{@card}-by")

    set(view, "by", "2.5")
    set(view, "create-if-missing", "true")
    set(view, "initial", "10")

    save(view, ctx.pipeline)

    assert [%{"settings" => settings}] = request_steps(ctx)

    assert settings == %{
             "operation" => "update",
             "store" => "counters",
             "key" => "hits",
             "mode" => "increment",
             "by" => 2.5,
             "create_if_missing" => true,
             "initial" => 10
           }
  end

  # A Configuration step may set create_if_missing, so it is a select whose
  # first choice leaves it out; Off is stored and wins (`Editor.ByMatch`).
  test "create if missing: From Configuration, Off stored", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view)

    set(view, "store", "counters")
    set(view, "key", "hits")
    set(view, "operation", "update")
    set(view, "mode", "increment")

    assert has_element?(
             view,
             "##{@card}-create-if-missing option[selected][value='']",
             "From Configuration (off)"
           )

    assert has_element?(view, "##{@card}-by[placeholder='From Configuration, else 1']")

    set(view, "create-if-missing", "false")
    save(view, ctx.pipeline)

    assert [%{"settings" => settings}] = request_steps(ctx)
    assert settings["create_if_missing"] == false
  end

  test "an update replace from a location, and a delete", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view)

    set(view, "store", "bodies")
    set(view, "key", "last")
    set(view, "operation", "update")
    set(view, "source", "from")

    assert has_element?(view, "##{@card}-locations")
    refute has_element?(view, "##{@card}-value")

    save(view, ctx.pipeline)
    assert [%{"settings" => settings}] = request_steps(ctx)
    assert settings["mode"] == "replace"
    assert %{"in" => _} = settings["from"]
    refute Map.has_key?(settings, "value")

    set(view, "operation", "delete")
    refute has_element?(view, "##{@card}-locations")
    refute has_element?(view, "##{@card}-ttl")

    save(view, ctx.pipeline)

    assert [%{"settings" => settings}] = request_steps(ctx)
    assert settings == %{"operation" => "delete", "store" => "bodies", "key" => "last"}
  end

  test "a list with a prefix and a limit takes no key", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view)

    set(view, "store", "users")
    set(view, "operation", "list")

    refute has_element?(view, "##{@card}-key")
    assert has_element?(view, "##{@card}-prefix")

    set(view, "prefix", "user:")
    set(view, "limit", "20")
    save(view, ctx.pipeline)

    assert [%{"settings" => settings}] = request_steps(ctx)

    assert settings == %{
             "operation" => "list",
             "store" => "users",
             "prefix" => "user:",
             "limit" => 20
           }
  end

  test "an invalidate names a cache of the pipeline and takes inputs, no store or key", ctx do
    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "container:cache"}
    })

    cache_list =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#pipeline-list-before-0-cache")
      |> LazyHTML.attribute("data-node-list")
      |> List.first()

    view
    |> element("#pipeline-add-step-before-0-cache")
    |> render_change(%{
      "_target" => ["add_step", cache_list],
      "add_step" => %{cache_list => "rewrite"}
    })

    add_step(view)
    card = "pipeline-step-before-1"

    set = fn field, value ->
      name = "#{card}-#{field}"
      view |> element("##{name}") |> render_change(%{"_target" => [name], name => value})
    end

    set.("store", "rates")
    set.("key", "k")
    set.("operation", "invalidate")

    refute has_element?(view, "##{card}-store")
    refute has_element?(view, "##{card}-key")
    # The pipeline's caches, as a select.
    assert has_element?(view, "select##{card}-cache option[value='cache-1']", "cache-1")

    set.("cache", "cache-1")
    set.("inputs", "{not json")
    assert has_element?(view, "##{card}-inputs-error", "not JSON")

    set.("inputs", ~s({"path": 1}))
    assert has_element?(view, "##{card}-inputs-error", "must be text")

    set.("inputs", ~s({"path": "/rates/${client_ip}"}))
    refute has_element?(view, "##{card}-inputs-error")

    save(view, ctx.pipeline)

    assert [
             %{"type" => "around", "plugin" => "response_cache"},
             %{"plugin" => "store", "settings" => settings}
           ] = request_steps(ctx)

    assert settings == %{
             "operation" => "invalidate",
             "cache" => "cache-1",
             "inputs" => %{"path" => "/rates/${client_ip}"}
           }

    {:ok, view, _html} =
      live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{card}-cache option[selected][value='cache-1']")
    assert has_element?(view, "##{card}-inputs", "/rates/${client_ip}")
  end
end
