defmodule Alternera.Mcp.ApiRoutes do
  @moduledoc """
  What an MCP tool module needs to serve its actions on the JSON:API too: a
  fragment with the `AshJsonApi.Resource` extension and the `tenant_id` a
  route's path carries (`/tenants/:tenant_id/…`; the tenant itself is set
  from the path by `AlterneraWeb.AshJsonApiRouter`, after its access checks).
  The module then lists its own routes:

      use Ash.Resource, domain: Alternera.Mcp, fragments: [Alternera.Mcp.ApiRoutes], …

      json_api do
        type "task-operation"

        routes do
          base "/tenants/:tenant_id"
          route :post, "/tasks/:task/finish", :finish_task
        end
      end

  A route runs the action the tool runs, so roles, masking, validation and
  the answer are the same. An API key is needed (`Checks.ApiKeyRole`); a
  browser session is refused, and so is the assistant's conversation key
  (`AlterneraWeb.Plugs.RefuseConversationKey`). A segment such as `:task` is
  the argument of that name, and the sentence a tool refuses with is a 422
  (`Mcp.ToolRefusal`).
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    extensions: [AshJsonApi.Resource, Alternera.Mcp.ToolActions]

  resource do
    require_primary_key? false
  end

  attributes do
    attribute :tenant_id, :uuid, public?: false
  end
end
