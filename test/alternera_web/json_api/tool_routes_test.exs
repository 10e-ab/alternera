defmodule AlterneraWeb.ToolRoutesTest do
  @moduledoc """
  The MCP tools' actions on the JSON:API (`Alternera.Mcp.ApiRoutes`): a
  route takes the action's arguments from the path, the query and the body,
  keeps the tool's roles and tenant, and answers a refusal's sentence. A
  sample per domain is read through the tool as well and compared.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.SpecsFixtures, only: [member: 2]
  import Alternera.TestHelpers

  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.ConversationKey
  alias Alternera.Licensing
  alias Alternera.Mcp

  setup do
    tenant = create_tenant()
    Map.merge(%{tenant: tenant}, client(tenant, :developer))
  end

  defp client(tenant, role) do
    key = create_api_key(member(tenant, to_string(role)), tenant, %{role: role})
    raw = key.__metadata__[:plaintext_api_key]

    api = fn method, path, body ->
      build_conn()
      |> put_req_header("authorization", "Bearer #{raw}")
      |> put_req_header("accept", "application/vnd.api+json")
      |> put_req_header("content-type", "application/vnd.api+json")
      |> dispatch(@endpoint, method, "/api/json" <> path, body && Jason.encode!(%{data: body}))
    end

    %{
      api: fn method, path, body -> api.(method, "/tenants/#{tenant.id}#{path}", body) end,
      raw: api
    }
  end

  # The same action as the MCP server runs it.
  defp tool(ctx, module, action, arguments) do
    actor = member_with_key(ctx.tenant, :tenant_admin)

    module
    |> Ash.ActionInput.for_action(action, arguments, actor: actor, tenant: ctx.tenant.id)
    |> Ash.run_action!()
    |> Jason.encode!()
    |> Jason.decode!()
  end

  describe "a tool's route" do
    test "takes the arguments from the path, the query and the body", ctx do
      task =
        ctx.api.(:post, "/tasks", %{title: "Map the fields", estimate_minutes: 30})
        |> json_response(201)

      assert %{"title" => "Map the fields", "estimate_minutes" => 30} = task

      assert %{"state" => "done"} =
               ctx.api.(:patch, "/tasks/#{task["id"]}", %{state: "done"}) |> json_response(200)

      assert %{"count" => 0} =
               ctx.api.(:get, "/tasks/search?open=true", nil) |> json_response(200)

      assert %{"count" => 1} = ctx.api.(:get, "/tasks/search", nil) |> json_response(200)
    end

    test "answers a refusal with a 422 and the tool's sentence", ctx do
      id = Ash.UUID.generate()

      assert %{"errors" => [error]} =
               ctx.api.(:patch, "/tasks/#{id}", %{title: "x"}) |> json_response(422)

      assert error["code"] == "refused"
      assert error["detail"] =~ "Task not found: #{id}"
    end

    test "refuses a missing argument and one there is not, in the body and the query", ctx do
      assert ctx.api.(:post, "/tasks", %{notes: "no title"}).status == 400
      assert ctx.api.(:post, "/tasks", %{title: "t", tittle: "typo"}).status == 400

      assert %{"errors" => [%{"source" => %{"parameter" => "opne"}}]} =
               ctx.api.(:get, "/tasks/search?opne=true", nil) |> json_response(400)

      assert ctx.api.(:post, "/tasks?title=t", %{title: "t"}).status == 400
    end

    test "takes a DELETE's arguments from the query", ctx do
      ctx.api.(:post, "/specs", %{name: "Orders"}) |> json_response(201)
      ctx.api.(:post, "/systems", %{name: "ERP", key: "erp"}) |> json_response(201)
      link = %{kind: "system", target: "erp", role: "sends"}
      ctx.api.(:post, "/specs/Orders/links", link) |> json_response(201)

      assert ctx.api.(:delete, "/specs/Orders/links?kind=system&target=erp&confirm=true", nil).status ==
               200

      assert %{"data" => []} = ctx.api.(:get, "/spec-links", nil) |> json_response(200)
    end
  end

  describe "who may" do
    test "a log viewer reads and does not write", ctx do
      viewer = client(ctx.tenant, :log_viewer)
      assert viewer.api.(:get, "/specs", nil).status == 200
      assert viewer.api.(:get, "/tasks/search", nil).status == 200

      for {path, body} <- [
            {"/specs", %{name: "Orders"}},
            {"/systems", %{name: "ERP"}},
            {"/usage-plans", %{name: "Gold"}},
            {"/schemas", %{name: "shop/order", source: "type: object"}}
          ] do
        assert {path, viewer.api.(:post, path, body).status} == {path, 403}
      end
    end

    test "a developer does not do what only a tenant admin does", ctx do
      assert ctx.api.(:get, "/token-signing-keys", nil).status == 403
      assert ctx.api.(:post, "/people", %{name: "Ada Park"}).status == 403
      admin = client(ctx.tenant, :tenant_admin)
      assert admin.api.(:post, "/people", %{name: "Ada Park"}).status == 201
    end

    test "nobody without a key, and no other tenant's key", ctx do
      other = client(create_tenant(), :tenant_admin)

      for path <- ["/specs", "/requests", "/tasks", "/tasks/search", "/systems/unassigned-hosts"] do
        url = "/tenants/#{ctx.tenant.id}#{path}"
        assert get(build_conn(), "/api/json" <> url).status == 401
        assert other.raw.(:get, url, nil).status == 403
      end
    end

    test "another tenant's record is not found by its id", ctx do
      spec = ctx.api.(:post, "/specs", %{name: "Orders"}) |> json_response(201)
      other = client(create_tenant(), :tenant_admin)
      assert ctx.api.(:get, "/specs/#{spec["id"]}", nil).status == 200
      assert other.api.(:get, "/specs/#{spec["id"]}", nil).status == 404
      assert other.api.(:get, "/specs/#{spec["id"]}/details", nil).status == 422
    end
  end

  test "a route answers what the tool answers, domain by domain", ctx do
    admin = Map.put(client(ctx.tenant, :tenant_admin), :tenant, ctx.tenant)
    admin.api.(:post, "/specs", %{name: "Orders", summary: "What flows"}) |> json_response(201)
    admin.api.(:post, "/systems", %{name: "ERP", key: "erp"}) |> json_response(201)
    admin.api.(:post, "/people", %{name: "Ada Park"}) |> json_response(201)
    admin.api.(:post, "/tasks", %{title: "Map"}) |> json_response(201)

    admin.api.(:post, "/schemas", %{name: "shop/order", source: "type: object"})
    |> json_response(201)

    admin.api.(:post, "/usage-plans", %{name: "Gold", rate_requests: 10, rate_per_seconds: 1})
    |> json_response(201)

    message = %{on: "system", id: "erp", body: "Down on Sunday"}
    admin.api.(:post, "/messages", message) |> json_response(201)
    alert = %{about: ["erp"], title: "ERP is slow"}
    alert = admin.api.(:post, "/alerts", alert) |> json_response(201)
    [type | _] = tool(admin, Mcp.IntakeTools, :list_request_types, %{})["request_types"]
    start = %{type: type["key"], title: "New order feed"}
    request = admin.api.(:post, "/requests", start) |> json_response(201)

    for {path, module, action, arguments} <- [
          {"/specs/Orders/details", Mcp.SpecTools, :get_spec, %{spec: "Orders"}},
          {"/requests/search", Mcp.IntakeTools, :list_requests, %{}},
          {"/requests/#{request["id"]}/details", Mcp.IntakeTools, :get_request,
           %{request: request["id"]}},
          {"/tasks/search", Mcp.WorkTools, :list_tasks, %{}},
          {"/messages/search?on=system&id=erp", Mcp.ConversationTools, :list_messages,
           %{on: "system", id: "erp"}},
          {"/systems/erp/details", Mcp.SystemTools, :get_system, %{system: "erp"}},
          {"/people/Ada%20Park/details", Mcp.PeopleTools, :get_person, %{person: "Ada Park"}},
          {"/alerts/search", Mcp.AlertTools, :list_alerts, %{}},
          {"/schemas/shop%2Forder/document", Mcp.SchemaTools, :get_schema, %{name: "shop/order"}},
          {"/usage-plans", Mcp.UsagePlanTools, :list_usage_plans, %{}},
          {"/settings", Mcp.SettingsTools, :get_tenant_settings, %{}},
          {"/auth-profiles", Mcp.AdminTools, :list_auth_profiles, %{}},
          {"/stores", Mcp.StoreTools, :list_stores, %{}},
          {"/pipeline-triggers", Mcp.TriggerTools, :list_pipeline_triggers, %{}},
          {"/pipelines/plugins", Mcp.PipelinesTools, :list_pipeline_plugins, %{}},
          {"/saved-searches", Mcp.SavedSearchTools, :list_saved_searches, %{}}
        ] do
      assert {path, admin.api.(:get, path, nil) |> json_response(200)} ==
               {path, tool(admin, module, action, arguments)}
    end

    assert alert["title"] == "ERP is slow"

    # And the record reads list them.
    for path <- ~w(specs requests tasks messages systems people alerts schemas) do
      %{"data" => records} = admin.api.(:get, "/#{path}", nil) |> json_response(200)
      assert {path, length(records)} == {path, 1}
    end

    assert %{"data" => [_ | _]} = admin.api.(:get, "/request-types", nil) |> json_response(200)
  end

  test "a request is not built over the API before a person agreed on its scenarios", ctx do
    admin = Map.put(client(ctx.tenant, :tenant_admin), :tenant, ctx.tenant)
    [type | _] = tool(admin, Mcp.IntakeTools, :list_request_types, %{})["request_types"]
    start = %{type: type["key"], title: "New order feed"}
    %{"id" => id} = admin.api.(:post, "/requests", start) |> json_response(201)

    Alternera.Repo.query!(
      "UPDATE intakes SET status = 'approved', version = 1, decision_version = 1, " <>
        "tests_first = true WHERE id = $1",
      [Ecto.UUID.dump!(id)]
    )

    scenario = %{kind: "added", feature: "Orders", text: "Paid orders", note: "Seen"}
    tool(admin, Mcp.WorkTools, :plan_request, %{request: id, scenarios: [scenario]})

    assert %{"errors" => [error]} =
             admin.api.(:post, "/requests/#{id}/status", %{to: "built"}) |> json_response(422)

    assert error["detail"] =~ "is not proven yet"

    # There is nowhere to agree, and what is sent along is not taken.
    for {method, path} <- [{:post, "/requests/#{id}/agree"}, {:patch, "/requests/#{id}"}] do
      admin.api.(method, path, %{tests_first: false, scenario_agreements: %{}})
    end

    assert %{"scenario_tests" => [%{"standing" => "note_waiting", "agreed_by" => nil}]} =
             admin.api.(:get, "/requests/#{id}/details", nil) |> json_response(200)
  end

  describe "what MCP holds back" do
    # The key the assistant's agent has, as `ConversationKey` mints it.
    defp conversation_key(tenant) do
      user = create_user(%{is_super_admin: true})

      {:ok, conversation} =
        Conversation.start(%{tenant_id: tenant.id}, actor: user)

      {:ok, _key, plaintext} =
        ConversationKey.mint(conversation, user)

      plaintext
    end

    test "the assistant's key works nowhere below /api", ctx do
      assert Alternera.Settings.get_assistant_data_access(ctx.tenant.id) == :config_only
      key = conversation_key(ctx.tenant)
      id = Ash.UUID.generate()

      for {method, path} <- [
            {:get, "/api/json/tenants/T/http-exchanges/#{id}/body"},
            {:get, "/api/tenants/T/http-exchanges/#{id}/body"},
            {:post, "/api/tenants/T/clients/#{id}/api-keys"},
            {:get, "/api/tenants/T/http-exchanges"},
            {:get, "/api/tenants/T/messages"},
            {:get, "/api/tenants/T/export"},
            {:post, "/api/tenants/T/export/selection"}
          ] do
        conn =
          build_conn()
          |> put_req_header("authorization", "Bearer #{key}")
          |> put_req_header("accept", "application/json")
          |> put_req_header("content-type", "application/json")
          |> dispatch(@endpoint, method, String.replace(path, "T", ctx.tenant.id), "{}")

        assert {path, conn.status} == {path, 403}
        assert conn.resp_body =~ "works on /mcp only"
      end
    end

    test "a tool the tenant turned off is off for its models, not for a program", ctx do
      admin = member(ctx.tenant, "tenant_admin")

      {:ok, _} =
        ContextOverrides.disable(ctx.tenant.id, "tool:list_tasks", admin)

      assert ctx.api.(:get, "/tasks/search", nil).status == 200
    end

    test "a tool whose feature is off has no route", ctx do
      assert ctx.api.(:get, "/resource-searches", nil).status == 200
      Licensing.put_test_override(:features, %{resources: false})
      assert ctx.api.(:get, "/resource-searches", nil).status == 404
    end
  end

  describe "an error" do
    test "of a missing licence is a 403, however the tool words it", ctx do
      Licensing.put_test_override(:features, %{
        version_history: false,
        persistent_store: false
      })

      admin = client(ctx.tenant, :tenant_admin)

      for {method, path, body, words} <- [
            {:get, "/settings/versions", nil, "version history requires a PRO license"},
            {:patch, "/stores/orders", %{kind: "persistent"},
             "needs the persistent_store licence"}
          ] do
        assert %{"errors" => [error]} = admin.api.(method, path, body) |> json_response(403)
        assert error["code"] == "feature_not_licensed"
        assert error["detail"] =~ words
      end
    end

    # What the JSON:API makes of an error of a tool's action.
    defp rendered(error) do
      [rendered] =
        AshJsonApi.Error.to_json_api_errors(
          Mcp,
          Mcp.WorkTools,
          Ash.Error.to_error_class(error),
          :action
        )

      rendered
    end

    test "that is an exception is a 500 without its text" do
      raised = RuntimeError.exception("secret of the house")
      {:error, rescued} = Mcp.ToolFailure.rescued(raised)

      for error <- [raised, rescued] do
        assert %{status_code: 500, detail: detail} = rendered(error)
        refute detail =~ "secret"
      end

      assert AshAi.ToToolError.to_tool_error(rescued) =~ "secret of the house"
    end
  end

  test "a tenant's shipped request types are there at the first read", ctx do
    assert %{"data" => [_ | _]} = ctx.api.(:get, "/request-types", nil) |> json_response(200)
  end

  test "a spec and a request are deleted, and exported one at a time over MCP", ctx do
    ctx.api.(:post, "/specs", %{name: "Orders"}) |> json_response(201)
    [type | _] = tool(ctx, Mcp.IntakeTools, :list_request_types, %{})["request_types"]
    start = %{type: type["key"], title: "New order feed"}
    request = ctx.api.(:post, "/requests", start) |> json_response(201)

    export = &tool(ctx, Mcp.VersionTools, :export_record, %{kind: &1, record: &2})
    assert %{"name" => "Orders", "yaml" => yaml} = export.("specs", "Orders")
    assert yaml =~ "name: Orders"
    assert <<"PK", _::binary>> = Base.decode64!(export.("requests", "New order feed")["data"])

    for {kind, record, words} <- [
          {"specs", "Nope", ~r/Nope/},
          {"pipelines", "x", ~r/Unknown kind/}
        ] do
      assert_raise Ash.Error.Unknown, words, fn -> export.(kind, record) end
    end

    viewer = client(ctx.tenant, :log_viewer)
    assert viewer.api.(:delete, "/specs/Orders", nil).status == 403
    assert ctx.api.(:delete, "/specs/Orders", nil).status == 200
    assert %{"data" => []} = ctx.api.(:get, "/specs", nil) |> json_response(200)

    assert viewer.api.(:delete, "/requests/#{request["id"]}", nil).status == 422
    assert ctx.api.(:delete, "/requests/#{request["id"]}", nil).status == 200
    assert %{"data" => []} = ctx.api.(:get, "/requests", nil) |> json_response(200)
  end

  test "a document's list leaves out the file's bytes", ctx do
    ctx.api.(:post, "/systems", %{name: "ERP", key: "erp"}) |> json_response(201)
    page = %{on: "system", id: "erp", name: "Notes", body: "Hello"}
    ctx.api.(:post, "/documents/pages", page) |> json_response(201)
    assert %{"data" => [document]} = ctx.api.(:get, "/documents", nil) |> json_response(200)
    assert document["attributes"]["name"] == "Notes"
    refute Map.has_key?(document["attributes"], "data")
  end

  describe "updated_since" do
    # Ids listed as changed at or after `since`.
    defp changed(ctx, path, since) do
      ctx.api.(:get, "/#{path}?updated_since=#{DateTime.to_iso8601(since)}", nil)
      |> json_response(200)
      |> Map.fetch!("data")
      |> Enum.map(& &1["id"])
    end

    test "a change to a part counts as a change of its record, and leaves updated_at", ctx do
      spec =
        ctx.api.(:post, "/specs", %{name: "Orders", features: [%{name: "Main"}]})
        |> json_response(201)

      system = ctx.api.(:post, "/systems", %{name: "ERP", key: "erp"}) |> json_response(201)
      before = ctx.api.(:get, "/specs/#{spec["id"]}", nil) |> json_response(200)
      since = DateTime.utc_now()
      assert changed(ctx, "specs", since) == []

      ctx.api.(:post, "/spec-scenarios", %{
        spec: "Orders",
        feature: "Main",
        text: "An order arrives"
      })
      |> json_response(201)

      assert changed(ctx, "specs", since) == [spec["id"]]
      now = ctx.api.(:get, "/specs/#{spec["id"]}", nil) |> json_response(200)

      assert get_in(now, ["data", "attributes", "updated_at"]) ==
               get_in(before, ["data", "attributes", "updated_at"])

      # Removing a part is a change too.
      %{"data" => [scenario]} = ctx.api.(:get, "/spec-scenarios", nil) |> json_response(200)
      since = DateTime.utc_now()
      assert ctx.api.(:delete, "/spec-scenarios/#{scenario["id"]}", nil).status == 200
      assert changed(ctx, "specs", since) == [spec["id"]]

      since = DateTime.utc_now()
      assert changed(ctx, "systems", since) == []
      ctx.api.(:post, "/tasks", %{title: "Check", system: "erp"}) |> json_response(201)
      assert changed(ctx, "systems", since) == [system["id"]]

      since = DateTime.utc_now()
      ctx.api.(:post, "/messages", %{on: "system", id: "erp", body: "Hi"}) |> json_response(201)
      assert changed(ctx, "systems", since) == [system["id"]]
    end

    test "a release is a change of its API definition", ctx do
      document = %{
        openapi: "3.1.0",
        info: %{title: "Orders", version: "1"},
        paths: %{"/orders" => %{get: %{responses: %{"200" => %{description: "OK"}}}}}
      }

      ctx.api.(:post, "/api-definitions/import", %{
        name: "Orders",
        namespace: "orders",
        hosts: ["orders.example.com"],
        text: Jason.encode!(document)
      })
      |> json_response(201)

      since = DateTime.utc_now()
      assert changed(ctx, "api-definitions", since) == []

      ctx.api.(:post, "/api-definitions/Orders/releases", %{version: "1.0.0"})
      |> json_response(201)

      assert [_] = changed(ctx, "api-definitions", since)
    end

    test "a kind without parts goes by its own updated_at", ctx do
      ctx.api.(:post, "/tasks", %{title: "Left alone"}) |> json_response(201)
      ctx.api.(:post, "/tasks", %{title: "Changed"}) |> json_response(201)
      %{"data" => tasks} = ctx.api.(:get, "/tasks", nil) |> json_response(200)
      %{"id" => id} = Enum.find(tasks, &(&1["attributes"]["title"] == "Changed"))

      since = DateTime.utc_now()
      assert changed(ctx, "tasks", since) == []

      ctx.api.(:patch, "/tasks/#{id}", %{title: "Changed again"}) |> json_response(200)
      assert changed(ctx, "tasks", since) == [id]
    end

    test "every kind that is exported takes it, and a time that is none is refused", ctx do
      since = DateTime.utc_now() |> DateTime.add(1, :hour)

      for path <-
            ~w(pipelines tests recipes schemas api-definitions specs requests systems people
                     request-types tasks messages documents variables environments clients reverse-sites) do
        assert {path, changed(ctx, path, since)} == {path, []}

        assert {path, ctx.api.(:get, "/#{path}?updated_since=yesterday", nil).status} ==
                 {path, 400}
      end
    end
  end

  test "the OpenAPI document has the new routes" do
    paths = build_conn() |> get("/api/json/open_api") |> json_response(200) |> Map.fetch!("paths")

    for path <- ["/specs", "/tasks/{task}/finish", "/alerts", "/usage-plans"],
        do: assert(paths["/tenants/{tenant_id}" <> path])
  end
end
