defmodule AlterneraWeb.Plugs.RefuseConversationKey do
  @moduledoc """
  Refuses the assistant's conversation key everywhere below `/api`: the key is
  made for `/mcp` (`Alternera.Assistant.ConversationKey`), and only there is
  it held to the tenant's `assistant_data_access` level, the tools the tenant
  turned off, the person's approval of a write and the assistant's own model
  calls (`Plugs.McpNormalizeInput`, `Assistant.ToolScope`).
  """

  @behaviour Plug

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn, only: [halt: 1, put_status: 2]

  alias Alternera.Accounts.ApiKey
  alias Alternera.Assistant.ToolScope

  require Logger

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    key = ApiKey.from_actor(Ash.PlugHelpers.get_actor(conn) || conn.assigns[:current_user])

    if ToolScope.conversation_key?(key) do
      Logger.warning(
        "[RefuseConversationKey] refused #{conn.method} #{conn.request_path} for the assistant " <>
          "of conversation #{key.conversation_id}: its key is for /mcp"
      )

      conn
      |> put_status(:forbidden)
      |> json(%{error: "The assistant's key works on /mcp only"})
      |> halt()
    else
      conn
    end
  end
end
