defmodule AlterneraProxyWeb.PipelinesLive.FlowContextTest do
  @moduledoc """
  What the flow canvas shows of a pipeline's declarations and context
  without a panel: Parameters and Context rows on the Pipeline card, and
  on each node chips for the context it writes (`→ name`) and reads
  (`← name`), in the pipeline's own frame and in a wrapper's and a
  callee's, following the draft.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Pipeline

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
