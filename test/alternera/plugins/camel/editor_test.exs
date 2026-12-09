defmodule Alternera.Plugins.Camel.EditorTest do
  @moduledoc """
  The Camel step editor (`Plugins.Camel.Editor`, on `PluginHosts.StepEditor`): the
  host select of the hosts the tenant may call, the operation (a text field
  while the host is not running: no pool runs here, so `catalogue/1` is
  `{:error, :not_found}`), free input rows and the To list; every change
  keeps the settings it does not touch.

  async: false — the hosts are the application environment's.
  """

  use AlterneraWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.CamelHostRun
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.PluginHosts
  alias Alternera.Plugins.Camel
  alias Alternera.Plugins.Camel.HostSpec

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    previous = Application.fetch_env(:alternera_plugin_camel, :hosts)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:alternera_plugin_camel, :hosts, value)
        :error -> Application.delete_env(:alternera_plugin_camel, :hosts)
      end
    end)

    tenant = create_tenant(%{name: "Camel Editor #{System.unique_integer([:positive])}"})
    Process.put(:editor_test_tenant, tenant)

    user =
      create_user(%{
        email: "external_editor_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Every host belongs to the tenant whose pool it is: a stand-in host
  # (`host/2`) runs a pool for its tenant whose member cannot start
  # (`CamelHostRun.unstartable/1`), so the editor sees a host it may call
  # that does not run. A real host the test starts itself.
  defp configure_hosts(hosts) do
    Application.put_env(:alternera_plugin_camel, :hosts, Enum.map(hosts, &Map.delete(&1, :owner)))

    for %{owner: owner} = entry <- hosts do
      entry = entry |> Map.delete(:owner) |> Map.put(:pool, %{min: 0, max: 1})
      start_supervised!(CamelHostRun.unstartable(PluginHosts.pool_child(Camel, entry, owner)))
    end

    :ok
  end

  # A host of the test's tenant, or of the tenant whose id is `owner`.
  defp host(name, owner \\ nil) do
    tenant = Process.get(:editor_test_tenant)

    %{
      name: name,
      tenant: if(owner, do: "someone-else", else: tenant.slug),
      owner: owner || tenant.id
    }
  end

  defp create_pipeline(tenant, before) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Ext #{System.unique_integer([:positive])}",
        host_pattern: "ext.example.com",
        priority: 50,
        before: before,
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

  defp add_step(view, plugin) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", "before"], "add_step" => %{"before" => plugin}})
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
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

  defp external_step(settings),
    do: %{"id" => "ext", "plugin" => "camel", "settings" => settings}

  test "with no hosts configured, a callout says so", %{conn: conn, tenant: tenant} do
    configure_hosts([])
    pipeline = create_pipeline(tenant, [])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "camel")

    assert has_element?(view, "##{@card}-no-hosts")
    assert has_element?(view, "##{@card}-host")
    refute has_element?(view, "##{@card}-operation")
  end

  test "the host select lists the hosts the tenant may call", %{conn: conn, tenant: tenant} do
    configure_hosts([host("erp"), host("crm"), host("other", Ecto.UUID.generate())])
    pipeline = create_pipeline(tenant, [])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "camel")

    refute has_element?(view, "##{@card}-no-hosts")
    assert has_element?(view, "##{@card}-host option[value='erp']")
    assert has_element?(view, "##{@card}-host option[value='crm']")
    refute has_element?(view, "##{@card}-host option[value='other']")
  end

  test "a host without a running pool takes the operation as text, and saves", %{
    conn: conn,
    tenant: tenant
  } do
    configure_hosts([host("erp")])
    pipeline = create_pipeline(tenant, [])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "camel")

    view |> element("##{@card}-host") |> render_change(%{"#{@card}-host" => "erp"})

    assert has_element?(view, "input##{@card}-operation[type='text']")
    assert has_element?(view, "##{@card}-operation-offline")

    type_into(view, "#{@card}-operation", "customer.lookup")

    view |> element("##{@card}-input-add") |> render_click()
    type_into(view, "#{@card}-input-0-name", "id")
    type_into(view, "#{@card}-input-0-value", "${path}")

    view
    |> element("##{@card}-input-0-omit")
    |> render_change(%{"_target" => ["#{@card}-omit-0"], "#{@card}-omit-0" => "true"})

    save(view, pipeline)

    assert [%{"plugin" => "camel", "settings" => settings}] = request_steps(pipeline, tenant)
    assert settings["host"] == "erp"
    assert settings["route"] == "customer.lookup"
    assert settings["inputs"] == [%{"name" => "id", "value" => "${path}", "omit_empty" => true}]
  end

  test "a bad input name is marked", %{conn: conn, tenant: tenant} do
    configure_hosts([host("erp")])
    pipeline = create_pipeline(tenant, [])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "camel")
    view |> element("##{@card}-input-add") |> render_click()

    type_into(view, "#{@card}-input-0-name", "9lives")
    assert has_element?(view, "##{@card}-input-0-name-error")

    type_into(view, "#{@card}-input-0-name", "lives")
    refute has_element?(view, "##{@card}-input-0-name-error")

    type_into(view, "#{@card}-input-0-name", "CamelSqlQuery")
    assert view |> element("##{@card}-input-0-name-error") |> render() =~ "Camel reserves"
  end

  test "a To row may take the answer's headers, one by key", %{conn: conn, tenant: tenant} do
    configure_hosts([host("erp")])
    pipeline = create_pipeline(tenant, [external_step(%{"host" => "erp", "route" => "op"})])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view |> element("##{@card}-to-add") |> render_click()
    assert has_element?(view, "select[id$=-output] option[value=headers]")

    [_, output] = Regex.run(~r/id="([^"]+-output)"/, render(element(view, "select[id$=-output]")))
    type_into(view, output, "headers")
    key = String.replace_suffix(output, "-output", "-key")
    assert has_element?(view, "##{key}")
  end

  describe "the host's protocol and recording" do
    defp host_on(name, protocol), do: Map.put(host(name), :protocol, protocol)

    test "an HTTP host shows its label and Recorded", %{conn: conn, tenant: tenant} do
      configure_hosts([host_on("web", :http2)])
      pipeline = create_pipeline(tenant, [external_step(%{"host" => "web", "route" => "op"})])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert view |> element("##{@card}-protocol") |> render() =~ "Protocol: HTTP/2"
      assert has_element?(view, "##{@card}-recording.alternera-pill-sky", "Recorded")
      assert has_element?(view, "##{@card}-recording-note", "exchange of its own")
    end

    test "a host over the port shows Not recorded", %{conn: conn, tenant: tenant} do
      configure_hosts([host_on("binary", :msgpack)])
      pipeline = create_pipeline(tenant, [])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "camel")
      view |> element("##{@card}-host") |> render_change(%{"#{@card}-host" => "binary"})

      assert view |> element("##{@card}-protocol") |> render() =~
               "Protocol: MessagePack over Ports"

      assert has_element?(view, "##{@card}-recording.alternera-pill-orange", "Not recorded")
      assert has_element?(view, "##{@card}-recording-note", "leave no exchange")
    end

    test "no host and an unknown host show neither", %{conn: conn, tenant: tenant} do
      configure_hosts([host_on("web", :http2)])
      pipeline = create_pipeline(tenant, [])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "camel")

      refute has_element?(view, "##{@card}-protocol")
      refute has_element?(view, "##{@card}-recording")
      refute has_element?(view, "##{@card}-recording-note")

      gone =
        create_pipeline(tenant, [external_step(%{"host" => "gone", "route" => "x.y"})])

      {:ok, view, _html} = live(conn, "/pipelines/#{gone.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "##{@card}-host-unknown")
      refute has_element?(view, "##{@card}-protocol")
      refute has_element?(view, "##{@card}-recording")
      refute has_element?(view, "##{@card}-recording-note")
    end

    test "a body on a host that does not serve HTTP is a warning", %{
      conn: conn,
      tenant: tenant
    } do
      configure_hosts([host_on("binary", :msgpack), host_on("web", :http2)])

      pipeline =
        create_pipeline(tenant, [external_step(%{"host" => "binary", "route" => "op"})])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      tick_send_body(view, true)

      assert has_element?(view, "##{@card}-body-note", "does not serve HTTP")

      view |> element("##{@card}-host") |> render_change(%{"#{@card}-host" => "web"})

      assert has_element?(view, "p##{@card}-body-note", "Only a host that serves HTTP")
      refute has_element?(view, "##{@card}-body-note", "does not serve HTTP")
    end
  end

  test "a stored host the tenant may not call is shown and noted", %{
    conn: conn,
    tenant: tenant
  } do
    configure_hosts([host("erp")])

    pipeline =
      create_pipeline(tenant, [external_step(%{"host" => "gone", "route" => "x.y"})])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@card}-host option[value='gone'][selected]")
    assert has_element?(view, "##{@card}-host-unknown")
    assert has_element?(view, "##{@card}-operation[value='x.y']")
  end

  test "a change keeps the settings it does not touch, a from input among them", %{
    conn: conn,
    tenant: tenant
  } do
    configure_hosts([host("erp")])

    from = %{"name" => "who", "from" => %{"in" => "request_headers", "name" => "X-User"}}
    target = %{"output" => "body", "to" => %{"in" => "vars", "name" => "customer"}}

    pipeline =
      create_pipeline(tenant, [
        external_step(%{
          "host" => "erp",
          "route" => "customer.lookup",
          "inputs" => [from, %{"name" => "id", "value" => "1"}],
          "targets" => [target]
        })
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@card}-input-0-value[placeholder^='Read from the']")

    type_into(view, "#{@card}-input-1-value", "${path}")
    type_into(view, "#{@card}-operation", "customer.find")
    save(view, pipeline)

    assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
    assert settings["host"] == "erp"
    assert settings["route"] == "customer.find"
    assert settings["targets"] == [target]
    assert settings["inputs"] == [from, %{"name" => "id", "value" => "${path}"}]
  end

  test "each input row picks where it goes; with a body Field is not offered", %{
    conn: conn,
    tenant: tenant
  } do
    configure_hosts([host("erp")])

    pipeline =
      create_pipeline(tenant, [
        external_step(%{
          "host" => "erp",
          "route" => "op",
          "inputs" => [%{"name" => "a", "value" => "1"}, %{"name" => "b", "value" => "2"}]
        })
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "##{@card}-input-0-as-field[aria-checked=true]")
    assert has_element?(view, "##{@card}-inputs-as-note")

    view |> element("##{@card}-input-0-as-property") |> render_click()
    assert has_element?(view, "##{@card}-input-0-as-property[aria-checked=true]")
    view |> element("##{@card}-input-1-as-field") |> render_click()

    tick_send_body(view, true)
    refute has_element?(view, "##{@card}-input-1-as-field")
    assert has_element?(view, "##{@card}-input-1-as-header[aria-checked=true]")
    save(view, pipeline)

    assert [%{"settings" => settings}] = request_steps(pipeline, tenant)

    assert settings["inputs"] == [
             %{"name" => "a", "value" => "1", "as" => "property"},
             %{"name" => "b", "value" => "2"}
           ]
  end

  test "remove drops an input row", %{conn: conn, tenant: tenant} do
    configure_hosts([host("erp")])

    pipeline =
      create_pipeline(tenant, [
        external_step(%{
          "host" => "erp",
          "route" => "op",
          "inputs" => [%{"name" => "a", "value" => "1"}, %{"name" => "b", "value" => "2"}]
        })
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view |> element("##{@card}-input-0-remove") |> render_click()
    save(view, pipeline)

    assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
    assert settings["inputs"] == [%{"name" => "b", "value" => "2"}]
  end

  defp tick_send_body(view, on?) do
    name = "#{@card}-send-body"

    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => if(on?, do: "true", else: "false")})
  end

  test "Send a body stores the side's body, and unticking drops source and content type", %{
    conn: conn,
    tenant: tenant
  } do
    configure_hosts([host("erp")])
    pipeline = create_pipeline(tenant, [external_step(%{"host" => "erp", "route" => "op"})])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "##{@card}-send-body[checked]")
    refute has_element?(view, "##{@card}-loc-source")
    refute has_element?(view, "##{@card}-content-type")

    tick_send_body(view, true)

    assert has_element?(view, "##{@card}-send-body[checked]")
    assert has_element?(view, "##{@card}-loc-source-in")
    assert has_element?(view, "##{@card}-content-type")
    assert has_element?(view, "##{@card}-body-note")

    type_into(view, "#{@card}-content-type", "text/csv")
    save(view, pipeline)

    assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
    assert settings["source"] == %{"in" => "request_body"}
    assert settings["content_type"] == "text/csv"

    tick_send_body(view, false)
    refute has_element?(view, "##{@card}-content-type")
    save(view, pipeline)

    assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
    refute Map.has_key?(settings, "source")
    refute Map.has_key?(settings, "content_type")
    assert settings["route"] == "op"
  end

  test "the source picker keeps its choice, and clearing the content type drops it", %{
    conn: conn,
    tenant: tenant
  } do
    configure_hosts([host("erp")])

    pipeline =
      create_pipeline(tenant, [
        external_step(%{
          "host" => "erp",
          "route" => "op",
          "source" => %{"in" => "request_headers", "name" => "X-Doc"},
          "content_type" => "text/csv"
        })
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "##{@card}-send-body[checked]")
    assert has_element?(view, "##{@card}-content-type[value='text/csv']")

    type_into(view, "#{@card}-content-type", "  ")

    # Back to the side's whole body: still stored, as the choice it is.
    kind = "#{@card}-loc-source-in"

    view
    |> element("##{kind}")
    |> render_change(%{"_target" => [kind], kind => "request_body"})

    save(view, pipeline)

    assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
    assert settings["source"] == %{"in" => "request_body"}
    refute Map.has_key?(settings, "content_type")
  end

  test "a bad content type is shown under its field", %{conn: conn, tenant: tenant} do
    configure_hosts([host("erp")])
    pipeline = create_pipeline(tenant, [external_step(%{"host" => "erp", "route" => "op"})])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    tick_send_body(view, true)
    type_into(view, "#{@card}-content-type", "csv")
    save(view, pipeline)

    assert has_element?(view, "##{@card}-content-type-error")
    assert has_element?(view, "##{@card}-content-type.alternera-input-error")
  end

  describe "routes written here" do
    defp writing(name), do: Map.put(host(name), :written_routes, %{components: ["log"]})

    defp route_source(view, source),
      do: view |> element("##{@card}-route-source-#{source}") |> render_click()

    # What the YAML editor's hook sends 400 ms after the last edit.
    defp write_routes(view, text),
      do:
        view
        |> element("##{@card}-definition")
        |> render_hook("written_routes_change", %{"text" => text})

    test "the control shows only for a host that takes written routes", %{
      conn: conn,
      tenant: tenant
    } do
      configure_hosts([host("erp"), writing("scratch")])
      pipeline = create_pipeline(tenant, [])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "camel")
      refute has_element?(view, "##{@card}-route-source")

      view |> element("##{@card}-host") |> render_change(%{"#{@card}-host" => "erp"})
      refute has_element?(view, "##{@card}-route-source")

      view |> element("##{@card}-host") |> render_change(%{"#{@card}-host" => "scratch"})
      assert has_element?(view, "##{@card}-route-source[role=radiogroup]")
      assert has_element?(view, "##{@card}-route-source-host[aria-checked=true]")
      assert has_element?(view, "##{@card}-route-source-written[aria-checked=false]")
      refute has_element?(view, "##{@card}-definition")
    end

    test "Written here starts a document, typing updates it, On the host drops it", %{
      conn: conn,
      tenant: tenant
    } do
      configure_hosts([writing("scratch")])
      pipeline = create_pipeline(tenant, [])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "camel")
      view |> element("##{@card}-host") |> render_change(%{"#{@card}-host" => "scratch"})

      route_source(view, "written")

      assert has_element?(view, "##{@card}-route-source-written[aria-checked=true]")

      assert has_element?(
               view,
               "##{@card}-definition[phx-hook=YamlText][data-language=camel_yaml]"
             )

      assert view |> element("textarea##{@card}-definition-source") |> render() =~
               "uri: direct:main"

      assert has_element?(view, "input##{@card}-operation[type=text][value=main]")
      assert has_element?(view, "##{@card}-operation-entry-note")
      refute has_element?(view, "##{@card}-operation-offline")
      refute has_element?(view, "##{@card}-definition-unavailable")

      save(view, pipeline)
      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
      assert settings["route"] == "main"
      assert settings["definition"] =~ "uri: direct:main"
      assert settings["definition"] =~ "simple: \"Hello ${body[name]}\""

      written = """
      - route:
          from:
            uri: direct:greet
            steps:
              - log: "hi"
      """

      write_routes(view, written)
      # The page giving the editor's own text back sends it no :set.
      refute_push_event(view, "written_routes:set", %{text: ^written})
      type_into(view, "#{@card}-operation", "greet")
      save(view, pipeline)

      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
      assert settings["definition"] == written
      assert settings["route"] == "greet"

      route_source(view, "host")
      refute has_element?(view, "##{@card}-definition")
      assert has_element?(view, "##{@card}-operation-offline")
      save(view, pipeline)

      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
      refute Map.has_key?(settings, "definition")
      assert settings["route"] == "greet"
    end

    test "a named route is kept when switching to Written here", %{conn: conn, tenant: tenant} do
      configure_hosts([writing("scratch")])

      pipeline =
        create_pipeline(tenant, [external_step(%{"host" => "scratch", "route" => "orders"})])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      route_source(view, "written")
      save(view, pipeline)

      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
      assert settings["route"] == "orders"
      assert is_binary(settings["definition"])
    end

    test "a document on a host that takes none is kept, with a warning", %{
      conn: conn,
      tenant: tenant
    } do
      configure_hosts([host("erp"), writing("scratch")])
      definition = "- route:\n    from:\n      uri: direct:main\n"

      pipeline =
        create_pipeline(tenant, [
          external_step(%{"host" => "erp", "route" => "main", "definition" => definition})
        ])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "##{@card}-definition-unavailable")
      assert view |> element("textarea##{@card}-definition-source") |> render() =~ "direct:main"
      assert has_element?(view, "##{@card}-route-source-written[aria-checked=true]")

      view |> element("##{@card}-host") |> render_change(%{"#{@card}-host" => "scratch"})
      refute has_element?(view, "##{@card}-definition-unavailable")
      assert has_element?(view, "textarea##{@card}-definition-source")
    end

    test "an empty document is shown under the textarea at save", %{conn: conn, tenant: tenant} do
      configure_hosts([writing("scratch")])
      pipeline = create_pipeline(tenant, [external_step(%{"host" => "scratch", "route" => "a"})])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      route_source(view, "written")
      write_routes(view, "  ")
      save(view, pipeline)

      # Camel 0.9.1 casts `definition` with the pattern \S, and the SDK
      # words a pattern error with the pattern itself.
      assert view |> element("##{@card}-definition-error") |> render() =~ "Definition must match"

      # The hook puts these on what a screen reader focuses.
      assert has_element?(
               view,
               "##{@card}-definition[data-aria-invalid='true'][data-aria-describedby='#{@card}-definition-error']"
             )
    end

    test "the editor's open gets the stored text, and a host shows no check while it answers none",
         %{conn: conn, tenant: tenant} do
      configure_hosts([host("erp")])
      definition = "- route:\n    from:\n      uri: direct:main\n"

      pipeline =
        create_pipeline(tenant, [
          external_step(%{"host" => "erp", "route" => "main", "definition" => definition})
        ])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      view |> element("##{@card}-definition") |> render_hook("written_routes_open", %{})

      assert_push_event(view, "written_routes:set", %{id: id, text: ^definition})
      assert id == "#{@card}-definition"

      # erp takes no written routes: there is nothing to check.
      render_async(view, 5_000)
      refute has_element?(view, "##{@card}-definition-check")
    end

    test "a host that takes written routes but is not running cannot check", %{
      conn: conn,
      tenant: tenant
    } do
      configure_hosts([Map.put(host("scratch"), :written_routes, %{})])

      pipeline =
        create_pipeline(tenant, [
          external_step(%{
            "host" => "scratch",
            "route" => "main",
            "definition" => "- route:\n    from:\n      uri: direct:main\n"
          })
        ])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      render_async(view, 10_000)

      assert has_element?(
               view,
               "##{@card}-definition-check[data-outcome='unavailable']",
               "Could not check"
             )

      refute has_element?(view, "##{@card}-definition-findings")
      refute has_element?(view, "##{@card}-listed")
    end

    test "a Command step shows no control", %{conn: conn, tenant: tenant} do
      previous = Application.fetch_env(:alternera_plugin_command, :hosts)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:alternera_plugin_command, :hosts, value)
          :error -> Application.delete_env(:alternera_plugin_command, :hosts)
        end
      end)

      Application.put_env(:alternera_plugin_command, :hosts, [writing("tools")])
      pipeline = create_pipeline(tenant, [])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "command")
      view |> element("##{@card}-host") |> render_change(%{"#{@card}-host" => "tools"})

      assert has_element?(view, "##{@card}-operation")
      refute has_element?(view, "##{@card}-route-source")
      refute has_element?(view, "##{@card}-definition")
    end
  end

  describe "with a running host" do
    @root Alternera.Plugins.Camel.HostSpec.default_root()

    if not HostSpec.built?(@root) do
      @describetag skip: "the Camel package's plugin_host is not built (mvn package)"
    end

    @describetag :tmp_dir
    @describetag timeout: 120_000

    setup ctx do
      # A copy the reload test edits, in a directory whose name holds no
      # comma: Camel splits its route patterns at commas, and a tmp_dir is
      # named after its test.
      routes =
        Path.join(
          System.tmp_dir!(),
          "alternera-camel-editor-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(routes)

      for file <- Path.wildcard(Path.join(@root, "examples/routes/*.yaml")),
          do: File.cp!(file, Path.join(routes, Path.basename(file)))

      on_exit(fn -> File.rm_rf(routes) end)

      entry = %{
        name: "erp",
        pool: %{min: 1, max: 1},
        root: @root,
        routes: ["file:" <> routes <> "/*.yaml"],
        log_path: Path.join(ctx.tmp_dir, "host.log"),
        tenant: ctx.tenant.slug,
        # A running host keeps the entry it started with: a test of
        # another `reload` tags it (`@tag reload: …`).
        reload: Map.get(ctx, :reload, true),
        written_routes: %{components: ["log"]}
      }

      configure_hosts([entry])

      start_supervised!(PluginHosts.pool_child(Camel, entry, ctx.tenant.id))

      assert ready?(System.monotonic_time(:millisecond) + 60_000)
      {:ok, routes: routes, entry: entry}
    end

    test "Reload has the host read its routes again, and the route list follows", %{
      conn: conn,
      tenant: tenant,
      routes: routes
    } do
      pipeline = create_pipeline(tenant, [external_step(%{"host" => "erp", "route" => "greet"})])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      refute has_element?(view, "##{@card}-operation option[value='fresh']")

      File.write!(Path.join(routes, "fresh.yaml"), """
      - route:
          id: fresh
          description: Written after the host started.
          from:
            uri: direct:fresh
            steps:
              - setBody:
                  constant: new
      """)

      view |> element("##{@card}-reload") |> render_click()
      render_async(view, 30_000)

      assert has_element?(view, "##{@card}-reload-status[data-outcome='ok']", "Reloaded")
      assert has_element?(view, "##{@card}-operation option[value='fresh']")

      File.write!(Path.join(routes, "fresh.yaml"), "- route: [not: {a route")
      view |> element("##{@card}-reload") |> render_click()
      render_async(view, 30_000)

      assert has_element?(view, "##{@card}-reload-status[data-outcome='error']", "as they were")
      assert has_element?(view, "##{@card}-operation option[value='fresh']")
    end

    @tag reload: :watch
    test "a host that reloads on its own says so, and its route list follows without Reload", %{
      conn: conn,
      tenant: tenant,
      routes: routes
    } do
      # The reload below stands in for the host's own, which a file change
      # starts.
      pipeline = create_pipeline(tenant, [external_step(%{"host" => "erp", "route" => "greet"})])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "##{@card}-auto-reload", "Auto reload is on")
      refute has_element?(view, "##{@card}-reload")

      File.write!(Path.join(routes, "watched.yaml"), """
      - route:
          id: watched
          from:
            uri: direct:watched
            steps:
              - setBody:
                  constant: seen
      """)

      assert {:ok, _ops} = PluginHosts.reload(Camel, "erp", tenant.id)
      refute has_element?(view, "##{@card}-operation option[value='watched']")

      view |> element("##{@card}-operation") |> render_focus()
      assert has_element?(view, "##{@card}-operation option[value='watched']")
    end

    @tag reload: false
    test "a host whose reload is off is not reloaded", ctx do
      assert {:error, :not_reloadable} = PluginHosts.reload(Camel, "erp", ctx.tenant.id)
    end

    test "Try calls the route with sample values and shows the answer and its trace", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        create_pipeline(tenant, [
          external_step(%{
            "host" => "erp",
            "route" => "tag",
            "inputs" => [
              %{"name" => "name", "value" => "${method}", "as" => "field"},
              %{"name" => "who", "value" => "Bea", "as" => "header"}
            ]
          })
        ])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view |> element("##{@card}-try-toggle") |> render_click()
      # A literal value is the sample; a template is not.
      assert has_element?(view, "##{@card}-try-1[value='Bea']")
      assert has_element?(view, "##{@card}-try-0[value='']")
      type_into(view, "#{@card}-try-0", "Ada")

      view |> element("##{@card}-try-run") |> render_click()
      render_async(view, 30_000)

      assert has_element?(view, "##{@card}-try-result[data-outcome='ok']")
      assert has_element?(view, "##{@card}-try-result-body", "Ada")
      assert has_element?(view, "##{@card}-try-result-body-find[data-mode='text']")
      assert has_element?(view, "##{@card}-try-result-headers", "Tagged-By")
      assert has_element?(view, "##{@card}-try-result-trace li")

      # Another route: the outcome was the other's.
      view
      |> element("##{@card}-operation")
      |> render_change(%{"_target" => ["#{@card}-operation"], "#{@card}-operation" => "greet"})

      refute has_element?(view, "##{@card}-try-result")
    end

    test "Try runs a route written here, a row with no stored as a Field", %{
      conn: conn,
      tenant: tenant
    } do
      # A row from Add input stores no "as": the step reads it as a field.
      document = """
      - route:
          from:
            uri: direct:main
            steps:
              - setBody:
                  simple: "Hello ${body[name]}"
      """

      pipeline =
        create_pipeline(tenant, [
          external_step(%{
            "host" => "erp",
            "route" => "main",
            "definition" => document,
            "inputs" => [%{"name" => "name", "value" => "Ada"}]
          })
        ])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view |> element("##{@card}-try-toggle") |> render_click()
      assert has_element?(view, "label[for='#{@card}-try-0']", "Field")

      view |> element("##{@card}-try-run") |> render_click()
      render_async(view, 30_000)

      assert has_element?(view, "##{@card}-try-result[data-outcome='ok']")
      assert has_element?(view, "##{@card}-try-result-body", "Hello Ada")
    end

    test "Try folds a long trace label under Show more, the time on the step's line", %{
      conn: conn,
      tenant: tenant,
      routes: routes
    } do
      text = String.duplicate("word ", 60)

      File.write!(Path.join(routes, "long.yaml"), """
      - route:
          id: long
          from:
            uri: direct:long
            steps:
              - log:
                  id: say
                  message: "#{text}"
              - setBody:
                  constant: done
      """)

      pipeline = create_pipeline(tenant, [external_step(%{"host" => "erp", "route" => "greet"})])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view |> element("##{@card}-reload") |> render_click()
      render_async(view, 30_000)

      view
      |> element("##{@card}-operation")
      |> render_change(%{"_target" => ["#{@card}-operation"], "#{@card}-operation" => "long"})

      view |> element("##{@card}-try-toggle") |> render_click()
      view |> element("##{@card}-try-run") |> render_click()
      render_async(view, 30_000)

      assert has_element?(view, "##{@card}-try-result[data-outcome='ok']")

      [line] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("##{@card}-try-result-trace li")
        |> Enum.filter(&(LazyHTML.text(&1) =~ "long › say"))

      [id] = LazyHTML.attribute(line, "id")
      assert has_element?(view, "##{id}", ~r/long › say · \d+ ms/)
      assert has_element?(view, "##{id}-label[data-capped] ##{id}-label-more", "Show more")
      assert has_element?(view, "##{id}-label-full", "log[#{String.trim_trailing(text)}")
    end

    test "Try shows where a route failed", %{conn: conn, tenant: tenant} do
      pipeline =
        create_pipeline(tenant, [
          external_step(%{
            "host" => "erp",
            "route" => "number",
            "inputs" => [%{"name" => "text", "value" => "twelve", "as" => "field"}]
          })
        ])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view |> element("##{@card}-try-toggle") |> render_click()
      view |> element("##{@card}-try-run") |> render_click()
      render_async(view, 30_000)

      assert has_element?(
               view,
               "##{@card}-try-result[data-outcome='error']",
               "NumberFormatException"
             )

      assert has_element?(view, "##{@card}-try-result-at", "step parse")
      assert has_element?(view, "##{@card}-try-result-trace li", "number › parse")
    end

    test "the route's inputs are listed, and Add puts each where the route reads it", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, [external_step(%{"host" => "erp", "route" => "greet"})])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "select##{@card}-operation")
      assert has_element?(view, "##{@card}-listed-0[data-status='missing']", "name")
      # One missing: no Add all.
      refute has_element?(view, "##{@card}-listed-add-all")

      view
      |> element("##{@card}-operation")
      |> render_change(%{"_target" => ["#{@card}-operation"], "#{@card}-operation" => "tag"})

      assert has_element?(view, "##{@card}-listed", "The route's expressions read:")
      assert has_element?(view, "##{@card}-listed-note")
      assert has_element?(view, "##{@card}-listed-0[data-status='missing']", "name")
      assert has_element?(view, "##{@card}-listed-1[data-status='missing']", "Header")
      assert has_element?(view, "##{@card}-listed-2[data-status='missing']", "Property")

      view |> element("##{@card}-listed-1-add") |> render_click()
      assert has_element?(view, "##{@card}-listed-1[data-status='sent']")
      assert has_element?(view, "##{@card}-input-0-as-header[aria-checked='true']")

      # Two are still missing.
      view |> element("##{@card}-listed-add-all") |> render_click()
      refute has_element?(view, "##{@card}-listed [data-status='missing']")
      refute has_element?(view, "##{@card}-listed-add-all")

      # An added row has no value yet, and an input needs one to save.
      for i <- 0..2, do: type_into(view, "#{@card}-input-#{i}-value", "v#{i}")
      save(view, pipeline)

      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)

      assert settings["inputs"] == [
               %{"name" => "who", "value" => "v0", "as" => "header"},
               %{"name" => "name", "value" => "v1", "as" => "field"},
               %{"name" => "role", "value" => "v2", "as" => "property"}
             ]
    end

    test "a row the route does not read, or reads elsewhere, is noted", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        create_pipeline(tenant, [
          external_step(%{
            "host" => "erp",
            "route" => "tag",
            "inputs" => [
              %{"name" => "whoo", "value" => "x"},
              %{"name" => "who", "value" => "Bea"}
            ]
          })
        ])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "##{@card}-input-0-listed", "Not read in the route's expressions")
      assert has_element?(view, "##{@card}-input-1-listed", "The route reads it as a header.")
      assert has_element?(view, "##{@card}-listed-1[data-status='elsewhere']")

      view |> element("##{@card}-input-1-listed-fix") |> render_click()

      refute has_element?(view, "##{@card}-input-1-listed")
      assert has_element?(view, "##{@card}-listed-1[data-status='sent']")
      assert has_element?(view, "##{@card}-input-1-as-header[aria-checked='true']")
    end

    test "with a body, a field the route reads is the body's", %{conn: conn, tenant: tenant} do
      pipeline =
        create_pipeline(tenant, [
          external_step(%{
            "host" => "erp",
            "route" => "tag",
            "source" => %{"in" => "request_body"}
          })
        ])

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "##{@card}-listed-0[data-status='body']", "In the body")
      refute has_element?(view, "##{@card}-listed-0-add")
      assert has_element?(view, "##{@card}-listed-1-add")
    end

    defp written_step(document, extra \\ %{}) do
      external_step(
        Map.merge(%{"host" => "erp", "route" => "main", "definition" => document}, extra)
      )
    end

    test "the YAML editor gets the host's vocabulary, the tenant's names and the inputs; a renamed input goes on its own",
         %{conn: conn, tenant: tenant} do
      document = """
      - route:
          from:
            uri: direct:main
            steps:
              - log: "${header.tier}"
      """

      step =
        written_step(document, %{
          "inputs" => [%{"name" => "tier", "value" => "1", "as" => "header"}]
        })

      pipeline = create_pipeline(tenant, [step])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      id = "#{@card}-definition"

      view |> element("##{id}") |> render_hook("written_routes_open", %{})
      render_async(view, 30_000)

      # A fetch first empties the schema, then the host's answer fills it.
      empty = %{}
      assert_push_event(view, "written_routes:schema", %{id: ^id, schema: ^empty})

      assert_push_event(
        view,
        "written_routes:schema",
        %{id: ^id, schema: %{"steps" => _} = schema},
        30_000
      )

      assert Map.has_key?(schema["steps"], "log")
      assert schema["routes"] |> is_list()
      assert schema["components"] |> Map.keys() |> Enum.sort() == ["direct", "log"]
      assert %{plain: plain, secret: secret} = schema["variables"]
      assert is_list(plain) and is_list(secret)
      assert schema["inputs"] == [%{"name" => "tier", "as" => "header"}]

      type_into(view, "#{@card}-input-0-name", "level")

      assert_push_event(view, "written_routes:schema", %{
        id: ^id,
        merge: true,
        schema: %{"inputs" => [%{"name" => "level", "as" => "header"}]}
      })

      # No host: the editor's schema is emptied, not left as erp's.
      view |> element("##{@card}-host") |> render_change(%{"#{@card}-host" => ""})
      assert_push_event(view, "written_routes:schema", %{id: ^id, schema: ^empty})
    end

    test "a database the editor asks about is read once, and a failure goes where the answer would",
         %{conn: conn, tenant: tenant} do
      document = """
      - route:
          from:
            uri: direct:main
            steps:
              - log: hi
      """

      pipeline = create_pipeline(tenant, [written_step(document, %{})])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      id = "#{@card}-definition"

      view |> element("##{id}") |> render_hook("written_routes_open", %{})
      render_async(view, 30_000)

      assert_push_event(
        view,
        "written_routes:schema",
        %{id: ^id, schema: %{"steps" => _}},
        30_000
      )

      # The host lists no data source: the answer is the host's refusal,
      # put where the names would go, so the editor stops asking.
      view |> element("##{id}") |> render_hook("written_routes_describe", %{"bean" => "erp"})
      render_async(view, 30_000)

      assert_push_event(
        view,
        "written_routes:schema",
        %{id: ^id, at: ["databases", "erp", "names"], value: %{"error" => message}},
        30_000
      )

      assert message =~ "not a bean a written route may use"

      view
      |> element("##{id}")
      |> render_hook("written_routes_describe", %{
        "bean" => "erp",
        "table" => %{"schema" => "dbo", "name" => "customer"}
      })

      render_async(view, 30_000)

      assert_push_event(
        view,
        "written_routes:schema",
        %{id: ^id, at: ["databases", "erp", "columns", "dbo.customer"], value: %{"error" => _}},
        30_000
      )

      # Asked again: nothing is read twice.
      view |> element("##{id}") |> render_hook("written_routes_describe", %{"bean" => "erp"})
      render_async(view, 5_000)
      refute_push_event(view, "written_routes:schema", %{at: ["databases", "erp", "names"]})
    end

    test "a written step the host refuses is marked on its line, and counted in words", %{
      conn: conn,
      tenant: tenant
    } do
      document = """
      - route:
          from:
            uri: direct:main
            steps:
              - to: "file:/tmp/x"
      """

      pipeline = create_pipeline(tenant, [written_step(document)])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      render_async(view, 30_000)

      id = "#{@card}-definition"

      assert_push_event(view, "written_routes:diagnostics", %{
        id: ^id,
        diagnostics: [%{line: line, severity: "error", message: message} | _]
      })

      assert is_integer(line) and line >= 1
      assert is_binary(message)

      assert has_element?(view, "##{@card}-definition-check[data-outcome='problems']", "error")

      assert has_element?(
               view,
               "##{@card}-definition-findings li[data-severity='error']",
               "Error"
             )

      assert has_element?(view, "##{@card}-definition-findings li", "line #{line}: ")

      # The step written again with only what the host takes.
      write_routes(view, """
      - route:
          from:
            uri: direct:main
            steps:
              - log: "hi"
      """)

      render_async(view, 30_000)

      assert has_element?(
               view,
               "##{@card}-definition-check[data-outcome='ok']",
               "No problems found"
             )

      refute has_element?(view, "##{@card}-definition-findings")
    end

    test "what the written entry reads is listed, and Add puts it in", %{
      conn: conn,
      tenant: tenant
    } do
      document = """
      - route:
          from:
            uri: direct:main
            steps:
              - setBody:
                  simple: "Hello ${body[name]}"
      """

      pipeline = create_pipeline(tenant, [written_step(document)])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      render_async(view, 30_000)

      assert has_element?(view, "##{@card}-definition-check[data-outcome='ok']")
      # The entry suggests the document's routes.
      assert has_element?(view, "input##{@card}-operation[data-suggestions*='main']")
      assert has_element?(view, "##{@card}-listed", "The route's expressions read:")
      assert has_element?(view, "##{@card}-listed-0[data-status='missing']", "name")

      view |> element("##{@card}-listed-0-add") |> render_click()
      render_async(view, 30_000)

      assert has_element?(view, "##{@card}-listed-0[data-status='sent']")
      assert has_element?(view, "##{@card}-input-0-as-field[aria-checked='true']")
      # An added row has no value yet, and an input needs one to save.
      type_into(view, "#{@card}-input-0-value", "Ada")
      save(view, pipeline)

      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
      assert settings["inputs"] == [%{"name" => "name", "value" => "Ada", "as" => "field"}]
    end

    defp ready?(deadline) do
      cond do
        match?({:ok, [%{status: :ready}]}, CamelHostRun.status(Camel, "erp")) ->
          true

        System.monotonic_time(:millisecond) >= deadline ->
          false

        true ->
          Process.sleep(25)
          ready?(deadline)
      end
    end
  end

  describe "with a database" do
    @h2 Path.wildcard(Path.join(HostSpec.default_root(), "target/test-lib/h2-*.jar"))

    if not HostSpec.built?(@root) or @h2 == [] do
      @describetag skip: "the Camel plugin_host is not built with H2 (mvn package -Ph2)"
    end

    @describetag :tmp_dir
    @describetag timeout: 120_000

    setup ctx do
      # Outside tmp_dir, whose name may hold a comma (Camel's routes
      # pattern) or a quote (H2's RUNSCRIPT path).
      dir =
        Path.join(System.tmp_dir!(), "alternera-camel-db-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      File.write!(Path.join(dir, "init.sql"), """
      CREATE TABLE IF NOT EXISTS CUSTOMER (ID INT NOT NULL PRIMARY KEY, NAME VARCHAR(80));
      """)

      File.write!(Path.join(dir, "db.yaml"), """
      - beans:
          - name: db
            type: org.h2.jdbcx.JdbcDataSource
            properties:
              url: "jdbc:h2:mem:#{Path.basename(dir)};DB_CLOSE_DELAY=-1;INIT=RUNSCRIPT FROM '#{dir}/init.sql'"
      """)

      entry = %{
        name: "erp",
        pool: %{min: 1, max: 1},
        root: @root,
        routes: ["file:" <> Path.join(dir, "db.yaml")],
        classpath: ["target/lib/*" | @h2],
        log_path: Path.join(ctx.tmp_dir, "host.log"),
        tenant: ctx.tenant.slug,
        written_routes: %{components: ["sql", "log"], beans: ["db"]}
      }

      configure_hosts([entry])
      start_supervised!(PluginHosts.pool_child(Camel, entry, ctx.tenant.id))
      assert ready?(System.monotonic_time(:millisecond) + 60_000)
      :ok
    end

    test "the editor gets a database's names, then a table's columns as a list", %{
      conn: conn,
      tenant: tenant
    } do
      document = """
      - route:
          from:
            uri: direct:main
            steps:
              - to: "sql:select id from customer?dataSource=#db"
      """

      pipeline = create_pipeline(tenant, [written_step(document, %{})])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      id = "#{@card}-definition"

      view |> element("##{id}") |> render_hook("written_routes_open", %{})
      render_async(view, 30_000)

      assert_push_event(
        view,
        "written_routes:schema",
        %{id: ^id, schema: %{"steps" => _}},
        30_000
      )

      view |> element("##{id}") |> render_hook("written_routes_describe", %{"bean" => "db"})
      render_async(view, 30_000)

      assert_push_event(
        view,
        "written_routes:schema",
        %{id: ^id, at: ["databases", "db", "names"], value: %{"tables" => tables}},
        30_000
      )

      assert %{"schema" => "PUBLIC", "name" => "CUSTOMER"} =
               Enum.find(tables, &(&1["name"] == "CUSTOMER"))

      view
      |> element("##{id}")
      |> render_hook("written_routes_describe", %{
        "bean" => "db",
        "table" => %{"schema" => "PUBLIC", "name" => "CUSTOMER"}
      })

      render_async(view, 30_000)

      assert_push_event(
        view,
        "written_routes:schema",
        %{id: ^id, at: ["databases", "db", "columns", "PUBLIC.CUSTOMER"], value: columns},
        30_000
      )

      assert [%{"name" => "ID"}, %{"name" => "NAME"}] = columns
    end

    test "a request without a name is logged and dropped", %{conn: conn, tenant: tenant} do
      document = """
      - route:
          from:
            uri: direct:main
            steps:
              - log: hi
      """

      pipeline = create_pipeline(tenant, [written_step(document, %{})])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      id = "#{@card}-definition"

      # The test log level is `:none`: let the step editor's warnings through.
      Logger.put_module_level(Alternera.PluginHosts.StepEditor, :warning)
      on_exit(fn -> Logger.delete_module_level(Alternera.PluginHosts.StepEditor) end)

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          view
          |> element("##{id}")
          |> render_hook("written_routes_describe", %{
            "bean" => "db",
            "table" => %{"schema" => "PUBLIC"}
          })
        end)

      assert log =~ "ignored written_routes_describe: no name"
      refute_push_event(view, "written_routes:schema", %{at: _})
    end
  end
end
