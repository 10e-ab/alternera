defmodule AlterneraProxyWeb.PipelinesLive.FlowContextTest do
  @moduledoc """
  What the flow canvas shows of a pipeline's declarations and context
  without a panel: Parameters and Context rows on the Pipeline card, and
  on each node chips for the context it writes (`→ name`) and reads
  (`← name`), in the pipeline's own frame and in a wrapper's and a
  callee's, following the draft. During a dry run the chips also carry
  the value, masked as the viewer may see it. A step's named values (a
  Script's declared outputs) are chips of their own.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, so a tenant's mask lists have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SettingsCache

  @writer %{
    "id" => "take-id",
    "plugin" => "script",
    "settings" => %{
      "language" => "lua",
      "source" => ~s|return req.headers["x-id"]|,
      "targets" => [%{"output" => "body", "to" => %{"in" => "context", "name" => "request_id"}}]
    }
  }

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-context-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Context #{System.unique_integer([:positive])}",
          host_pattern: "flow-context-#{tenant.id}.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp owner(tenant, names \\ ["request_id"]) do
    create_pipeline(tenant, %{
      priority: 10,
      context: Enum.map(names, &%{"name" => &1, "type" => "text"}),
      before: [@writer],
      implementation: [%{"id" => "continue", "plugin" => "continue"}]
    })
  end

  defp script(id, source),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source}
    }

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view
  end

  defp chip(path, kind, name \\ nil) do
    suffix = if name, do: "-#{name}", else: ""
    "[id='pipeline-flow-node-#{path}-context-#{kind}#{suffix}']"
  end

  defp eventually(check, tries \\ 50) do
    cond do
      check.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(check, tries - 1)
    end
  end

  describe "a step's named values" do
    test "a Script shows its declared outputs, three then how many more", %{
      conn: conn,
      tenant: tenant
    } do
      step =
        "calc"
        |> script("outputs.a = 1\nreturn nil")
        |> put_in(["settings", "outputs"], Enum.map(~w(a b c d), &%{"name" => &1}))

      view = open(conn, create_pipeline(tenant, %{before: [step]}))
      box = "[id='pipeline-flow-node-before/0-outputs']"

      assert has_element?(view, box, "Outputs")
      assert has_element?(view, "[id='pipeline-flow-node-before/0-outputs-outputs-c']", "c")
      refute has_element?(view, "[id='pipeline-flow-node-before/0-outputs-outputs-d']")
      assert has_element?(view, "[id='pipeline-flow-node-before/0-outputs-more']", "+1")
      assert has_element?(view, "#{box}[title*='steps.calc.outputs.d']")
    end

    test "without a declaration, what the script assigns; nothing without any", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        create_pipeline(tenant, %{
          before: [script("calc", "outputs.sum = 1\nreturn nil"), script("plain", "return nil")]
        })

      view = open(conn, pipeline)

      assert has_element?(view, "[id='pipeline-flow-node-before/0-outputs-outputs-sum']")
      refute has_element?(view, "[id='pipeline-flow-node-before/1-outputs']")
    end
  end

  describe "the Pipeline card" do
    test "lists the declared parameters and context", %{conn: conn, tenant: tenant} do
      pipeline =
        create_pipeline(tenant, %{
          parameters: [%{"name" => "region", "type" => "text"}],
          context: [%{"name" => "tenant_code", "type" => "text"}]
        })

      view = open(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-pipeline-card-parameters .font-mono", "region")
      assert has_element?(view, "#pipeline-flow-pipeline-card-context .font-mono", "tenant_code")
      refute has_element?(view, "#pipeline-flow-pipeline-card-context-more")
    end

    test "leaves out a row with nothing declared", %{conn: conn, tenant: tenant} do
      view = open(conn, create_pipeline(tenant, %{}))

      refute has_element?(view, "#pipeline-flow-pipeline-card-parameters")
      refute has_element?(view, "#pipeline-flow-pipeline-card-context")
    end

    test "shows three names then how many more, all of them in its title", %{
      conn: conn,
      tenant: tenant
    } do
      names = Enum.map(1..5, &"name_#{&1}")

      pipeline =
        create_pipeline(tenant, %{context: Enum.map(names, &%{"name" => &1, "type" => "text"})})

      view = open(conn, pipeline)
      row = "#pipeline-flow-pipeline-card-context"

      assert has_element?(view, "#{row}-name_3")
      refute has_element?(view, "#{row}-name_4")
      assert has_element?(view, "#{row}-more", "+2")
      assert has_element?(view, "#{row}[title='#{Enum.join(names, ", ")}']")
    end

    test "shows a private pipeline's rows beside its Parameters box", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        create_pipeline(tenant, %{
          private: true,
          parameters: [%{"name" => "item_number", "type" => "text", "required" => true}]
        })

      view = open(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-pipeline-card-parameters-item_number")
      assert has_element?(view, "#pipeline-flow-param-item_number")
    end
  end

  describe "a step's chips" do
    test "a write shows its arrow, its name and in words what it does", %{
      conn: conn,
      tenant: tenant
    } do
      view = open(conn, owner(tenant))
      chip = chip("before/0", "write", "request_id")

      assert has_element?(view, chip, "→ request_id")
      assert has_element?(view, "#{chip}[title='Writes context request_id']")
      # Inside the node, so a click on a chip still picks it.
      assert has_element?(view, "[data-flow-node='before/0'] #{chip}")
    end

    test "a read shows its arrow, its name and in words what it does", %{
      conn: conn,
      tenant: tenant
    } do
      owner(tenant)
      pipeline = create_pipeline(tenant, %{before: [script("use", "return context.request_id")]})
      view = open(conn, pipeline)
      chip = chip("before/0", "read", "request_id")

      assert has_element?(view, chip, "← request_id")
      assert has_element?(view, "#{chip}[title='Reads context request_id']")
    end

    test "a step using no context has none", %{conn: conn, tenant: tenant} do
      view = open(conn, create_pipeline(tenant, %{}))

      assert has_element?(view, "[data-flow-node='implementation/0']")
      refute has_element?(view, "[id='pipeline-flow-node-implementation/0-context']")
    end

    test "a Script reading the whole context gets a generic chip", %{conn: conn, tenant: tenant} do
      pipeline =
        create_pipeline(tenant, %{before: [script("all", "for k in pairs(context) do end")]})

      view = open(conn, pipeline)
      chip = chip("before/0", "whole")

      assert has_element?(view, chip, "← context")
      assert has_element?(view, "#{chip}[title='Reads the whole context']")
    end

    test "are capped, the rest counted and listed in the title", %{conn: conn, tenant: tenant} do
      names = ~w(a b c d e)
      owner(tenant, ["request_id" | names])

      source = Enum.map_join(names, " .. ", &"context.#{&1}")
      pipeline = create_pipeline(tenant, %{before: [script("use", "return #{source}")]})
      view = open(conn, pipeline)

      assert has_element?(view, chip("before/0", "read", "c"))
      refute has_element?(view, chip("before/0", "read", "d"))
      assert has_element?(view, "[id='pipeline-flow-node-before/0-context-more']", "+2")

      assert has_element?(
               view,
               "[id='pipeline-flow-node-before/0-context'][title*='Reads context e']"
             )
    end

    test "a Choice's conditions show on its head", %{conn: conn, tenant: tenant} do
      owner(tenant)

      pipeline =
        create_pipeline(tenant, %{
          before: [
            %{
              "id" => "pick",
              "type" => "choice",
              "branches" => [
                %{
                  "when" => [
                    %{"type" => "context", "name" => "request_id", "operator" => "exists"}
                  ],
                  "steps" => []
                }
              ],
              "otherwise" => []
            }
          ]
        })

      view = open(conn, pipeline)

      assert has_element?(
               view,
               "[data-flow-node='before/0'] #{chip("before/0", "read", "request_id")}"
             )
    end

    test "a Call step shows what it reads, its callee shut and open", %{
      conn: conn,
      tenant: tenant
    } do
      owner(tenant)
      callee = create_pipeline(tenant, %{private: true})

      pipeline =
        create_pipeline(tenant, %{
          before: [
            %{
              "id" => "call-it",
              "plugin" => "call",
              "settings" => %{
                "pipeline_id" => callee.id,
                "inputs" => [%{"name" => "id", "value" => "${context.request_id}"}]
              }
            }
          ]
        })

      view = open(conn, pipeline)
      chip = chip("before/0", "read", "request_id")
      assert has_element?(view, "[data-flow-node='before/0'] #{chip}")

      view |> element("#pipeline-flow-calls") |> render_click()

      assert has_element?(view, "#pipeline-flow-frame-c0")
      assert has_element?(view, "[data-flow-node='before/0'] #{chip}")
    end
  end

  describe "in the frames drawn with the pipeline" do
    test "a wrapper's steps show the wrapper's context", %{conn: conn, tenant: tenant} do
      owner(tenant)
      pipeline = create_pipeline(tenant, %{})
      view = open(conn, pipeline)

      refute has_element?(view, chip("w0:before/0", "write", "request_id"))

      view |> element("#pipeline-flow-wrappers") |> render_click()

      assert has_element?(
               view,
               "#pipeline-flow-frame-w0 #{chip("w0:before/0", "write", "request_id")}"
             )
    end

    test "a callee's steps show the callee's context", %{conn: conn, tenant: tenant} do
      owner(tenant)

      callee =
        create_pipeline(tenant, %{
          private: true,
          before: [script("use", "return context.request_id")]
        })

      pipeline =
        create_pipeline(tenant, %{
          after: [
            %{"id" => "c", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
          ]
        })

      view = open(conn, pipeline)
      view |> element("#pipeline-flow-calls") |> render_click()

      assert has_element?(
               view,
               "#pipeline-flow-frame-c0 #{chip("c0:before/0", "read", "request_id")}"
             )
    end
  end

  describe "during a dry run" do
    defp writer_of(id, name, source),
      do: put_in(script(id, source), ["settings", "targets"], [target("context", name)])

    defp reader_of(id, name),
      do:
        put_in(script(id, ~s|return context.#{name} or "unset"|), ["settings", "targets"], [
          target("vars", "seen_#{id}")
        ])

    defp target(place, name),
      do: %{"output" => "body", "to" => %{"in" => place, "name" => name}}

    defp pipeline_of(tenant, steps, names \\ ["request_id"]) do
      create_pipeline(tenant, %{
        context: Enum.map(names, &%{"name" => &1, "type" => "text"}),
        before: steps
      })
    end

    defp exchange_of(tenant, headers \\ %{"x-id" => "7f3a"}) do
      create_http_exchange(tenant, %{
        url: "https://flow-context-#{tenant.id}.example.com/a",
        request_headers: headers
      })
    end

    defp dry_run(conn, pipeline, exchange) do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
      render_async(view)
      view
    end

    defp value_of(path, kind, name),
      do: "[id='pipeline-flow-node-#{path}-context-#{kind}-#{name}-value']"

    defp text_at(view, selector) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.text()
      |> String.trim()
    end

    test "a write and a later read show the value, the title all of it", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        pipeline_of(tenant, [@writer, reader_of("use", "request_id")])

      view = dry_run(conn, pipeline, exchange_of(tenant))

      write = chip("before/0", "write", "request_id")
      read = chip("before/1", "read", "request_id")

      assert has_element?(view, write, "→ request_id")
      assert has_element?(view, value_of("before/0", "write", "request_id"), "= 7f3a")
      assert has_element?(view, "#{write}[title='Writes context request_id = 7f3a']")

      assert has_element?(view, read, "← request_id")
      assert has_element?(view, value_of("before/1", "read", "request_id"), "= 7f3a")
      assert has_element?(view, "#{read}[title='Reads context request_id = 7f3a']")

      assert has_element?(
               view,
               "[id='pipeline-flow-node-before/1-context'][title='Reads context request_id = 7f3a']"
             )
    end

    test "without a preview a chip has no value and today's title", %{
      conn: conn,
      tenant: tenant
    } do
      view = open(conn, pipeline_of(tenant, [@writer, reader_of("use", "request_id")]))

      refute has_element?(view, value_of("before/0", "write", "request_id"))
      refute has_element?(view, value_of("before/1", "read", "request_id"))

      assert has_element?(
               view,
               "#{chip("before/0", "write", "request_id")}[title='Writes context request_id']"
             )

      assert has_element?(
               view,
               "#{chip("before/1", "read", "request_id")}[title='Reads context request_id']"
             )
    end

    test "a step in a branch that did not run has no value", %{conn: conn, tenant: tenant} do
      choice = %{
        "id" => "pick",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [%{"type" => "method", "value" => "POST"}],
            "steps" => [
              writer_of("no", "request_id", ~s|return "unrun"|),
              reader_of("nor", "request_id")
            ]
          }
        ],
        "otherwise" => [writer_of("yes", "request_id", ~s|return "taken"|)]
      }

      view = dry_run(conn, pipeline_of(tenant, [choice]), exchange_of(tenant))

      assert has_element?(
               view,
               value_of("before/0/otherwise/0", "write", "request_id"),
               "= taken"
             )

      unrun = "before/0/branch:0"
      assert has_element?(view, chip("#{unrun}/0", "write", "request_id"))
      refute has_element?(view, value_of("#{unrun}/0", "write", "request_id"))

      assert has_element?(
               view,
               "#{chip("#{unrun}/1", "read", "request_id")}[title='Reads context request_id']"
             )

      refute has_element?(view, value_of("#{unrun}/1", "read", "request_id"))
    end

    test "a step that ran and read a name not set says so", %{conn: conn, tenant: tenant} do
      pipeline = pipeline_of(tenant, [reader_of("early", "request_id")])

      view = dry_run(conn, pipeline, exchange_of(tenant))

      assert has_element?(
               view,
               "#{chip("before/0", "read", "request_id")}[title='Reads context request_id (not set in this run)']"
             )

      refute has_element?(view, value_of("before/0", "read", "request_id"))
    end

    test "the whole context gets no value", %{conn: conn, tenant: tenant} do
      source = "for k in pairs(context) do end return 1"
      all = put_in(script("all", source), ["settings", "targets"], [target("vars", "seen")])
      view = dry_run(conn, pipeline_of(tenant, [@writer, all]), exchange_of(tenant))

      assert has_element?(
               view,
               "#{chip("before/1", "whole")}[title='Reads the whole context']",
               "← context"
             )

      refute has_element?(view, "[id='pipeline-flow-node-before/1-context-whole-value']")
    end

    test "a long value is whole in the title and cut in the chip", %{conn: conn, tenant: tenant} do
      long = String.duplicate("ab", 100)
      pipeline = pipeline_of(tenant, [writer_of("take", "request_id", ~s|return "#{long}"|)])

      view = dry_run(conn, pipeline, exchange_of(tenant))

      assert has_element?(
               view,
               "#{chip("before/0", "write", "request_id")}[title='Writes context request_id = #{long}']"
             )

      assert text_at(view, value_of("before/0", "write", "request_id")) ==
               "= " <> String.slice(long, 0, 80) <> "…"
    end

    test "a masked name stays masked for a viewer, in text and titles", %{conn: conn} do
      secret = "hunter2-chip-secret"
      tenant = create_tenant(%{mask_headers: ["client_secret"]})
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      pipeline =
        pipeline_of(
          tenant,
          [
            writer_of("take", "client_secret", ~s|return req.headers["client_secret"]|),
            reader_of("use", "client_secret")
          ],
          ["client_secret"]
        )

      viewer = MaskingFixtures.member(tenant, "log_viewer")

      view =
        conn
        |> log_in_user(viewer)
        |> dry_run(pipeline, exchange_of(tenant, %{"client_secret" => secret}))

      mask = DataMasker.mask_value()

      assert has_element?(view, value_of("before/0", "write", "client_secret"), "= #{mask}")
      assert has_element?(view, value_of("before/1", "read", "client_secret"), "= #{mask}")

      chips =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(".alternera-flow-context")
        |> LazyHTML.to_html()

      assert chips =~ "client_secret"
      refute chips =~ secret
      refute render(view) =~ secret
    end
  end

  describe "the draft" do
    setup %{tenant: tenant, user: user} do
      pipeline =
        create_pipeline(tenant, %{
          before: [%{"id" => "tag", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}]
        })

      key = Sessions.key(tenant.id, :pipeline, pipeline.id)

      on_exit(fn ->
        if pid = Sessions.lookup(key),
          do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
      end)

      {:ok, pipeline: pipeline, key: key, agent: agent(user)}
    end

    defp agent(user) do
      %{
        user
        | __metadata__:
            Map.put(user.__metadata__ || %{}, :api_key, %{role: :tenant_admin, name: "dev-agent"})
      }
    end

    defp agent_joins(key, agent) do
      session = Sessions.lookup(key)
      {:ok, id, _snapshot} = Session.join(session, agent, lease: true)
      {session, id}
    end

    test "changes the chips and the rows as it changes", %{
      conn: conn,
      pipeline: pipeline,
      key: key,
      agent: agent
    } do
      view = open(conn, pipeline)
      assert render(view)

      refute has_element?(view, chip("before/0", "read", "request_id"))
      refute has_element?(view, "#pipeline-flow-pipeline-card-context")

      {session, id} = agent_joins(key, agent)

      {:ok, _rev} =
        Session.apply(session, id, %{
          "type" => "set_settings",
          "id" => "tag",
          "settings" => %{"rewrites" => [%{"value" => "${context.request_id}"}]}
        })

      assert eventually(fn -> has_element?(view, chip("before/0", "read", "request_id")) end)

      {:ok, _rev} =
        Session.apply(session, id, %{
          "type" => "set_context",
          "context" => [%{"name" => "request_id", "type" => "text"}]
        })

      assert eventually(fn ->
               has_element?(view, "#pipeline-flow-pipeline-card-context-request_id")
             end)
    end
  end
end
