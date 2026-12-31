defmodule AlterneraWeb.JsonApi.RequestPlanTest do
  @moduledoc """
  A request's plan is the builder's to read, over JSON:API as on the page
  and in the MCP tools: empty for a log viewer, the requester included.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types

  @plan %{analysis: "Found: x", decisions: "Do: y", handover_draft: "Dear: z"}

  setup do
    tenant = create_tenant()

    [admin, developer, viewer] =
      for role <- [:tenant_admin, :developer, :log_viewer],
          do: create_user(%{current_tenant_id: tenant.id, role: role})

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text", "required" => true}
      ])

    {:ok, request} =
      Submissions.start(tenant.id, viewer, type.id, "Orders", %{"purpose" => "Sync"})

    {:ok, request} = Submissions.submit(request, viewer, %{})
    {:ok, request} = Submissions.plan(request, admin, @plan)

    %{tenant: tenant, request: request, developer: developer, viewer: viewer}
  end

  defp read(ctx, user, role, path) do
    ctx.conn
    |> put_req_header(
      "authorization",
      "Bearer #{create_api_key(user, ctx.tenant, %{role: role}).__metadata__.plaintext_api_key}"
    )
    |> put_req_header("accept", "application/vnd.api+json")
    |> get("/api/json/tenants/#{ctx.tenant.id}/requests#{path}")
  end

  defp plan(attributes), do: Map.take(attributes, ~w(analysis decisions handover_draft))

  test "one request and the list leave the plan out for a log viewer", ctx do
    %{"data" => one} =
      ctx |> read(ctx.viewer, :log_viewer, "/#{ctx.request.id}") |> json_response(200)

    %{"data" => [listed]} = ctx |> read(ctx.viewer, :log_viewer, "") |> json_response(200)

    for %{"attributes" => attributes} <- [one, listed] do
      assert attributes["title"] == "Orders"
      assert attributes |> plan() |> Map.values() |> Enum.all?(&is_nil/1)
    end
  end

  test "a field asked for by name is left out too", ctx do
    body =
      ctx
      |> read(ctx.viewer, :log_viewer, "/#{ctx.request.id}?fields[request]=decisions")
      |> json_response(200)

    refute inspect(body) =~ "Do: y"
  end

  test "a developer reads it", ctx do
    %{"data" => one} =
      ctx |> read(ctx.developer, :developer, "/#{ctx.request.id}") |> json_response(200)

    assert plan(one["attributes"]) == Map.new(@plan, fn {k, v} -> {to_string(k), v} end)
  end

  test "it is nothing to filter or sort on", ctx do
    for query <- ["?filter[decisions][contains]=Do", "?sort=decisions"] do
      assert read(ctx, ctx.viewer, :log_viewer, query).status == 400
    end
  end
end
