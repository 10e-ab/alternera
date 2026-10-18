defmodule ReactiveProxy.Mcp.AssistantTools do
  @moduledoc """
  The assistant's permission-prompt tool (spec 057): the coding agent calls
  `assistant_permission` before a built-in tool that writes or runs
  something (`--permission-prompt-tool mcp__reactive_proxy__assistant_permission`),
  and the call blocks until the user answers the card in the sidebar or
  the card times out (`ReactiveProxy.Assistant.Permissions`, 600 s).

  Only a conversation key may call it; `ReactiveProxyWeb.Plugs.McpNormalizeInput`
  hides it from every other key, gates it on the `:assistant` licence and
  reshapes the agent's call (`{tool_name, input, tool_use_id}` at the top
  level, where AshAi expects `input` to hold the action's arguments: the
  agent's own `input` arrives here as `tool_input`).

  The answer is the map the agent expects, sent as the tool's JSON text:
  `%{"behavior" => "allow", "updatedInput" => input}` or
  `%{"behavior" => "deny", "message" => why}`. Every failure on our side
  is a deny, so the agent never runs a tool nobody approved.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Accounts.ApiKey
  alias ReactiveProxy.Assistant.Permissions
  alias ReactiveProxy.Mcp.ErrorLog

  require Logger

  actions do
    action :assistant_permission, :map do
      description """
      Asks the user, in the assistant sidebar, whether the coding agent may run
      a tool. Called by the agent itself, only with the assistant's key.
      """

      argument :tool_name, :string,
        allow_nil?: false,
        description: "The tool the agent wants to run."

      argument :tool_input, :map,
        allow_nil?: false,
        default: %{},
        description: "That tool's input, as the agent would call it."

      argument :tool_use_id, :string, description: "The agent's id for the tool call."

      run fn input, context ->
        tool_input = input.arguments.tool_input || %{}

        case ApiKey.from_actor(context.actor) do
          %{conversation_id: conversation_id} when is_binary(conversation_id) ->
            request = %{
              tool_name: input.arguments.tool_name,
              input: tool_input,
              tool_use_id: input.arguments[:tool_use_id],
              user_id: context.actor.id
            }

            {:ok, answer(Permissions.ask(conversation_id, request), tool_input, conversation_id)}

          _other ->
            message = "assistant_permission is only for the assistant's own key"
            ErrorLog.log("answer assistant_permission", message)
            {:error, message}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action(:assistant_permission) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end
  end

  defp answer({:ok, :allowed}, tool_input, _conversation_id),
    do: %{"behavior" => "allow", "updatedInput" => tool_input}

  defp answer({:ok, :denied}, _tool_input, _conversation_id),
    do: deny("Denied in the assistant sidebar")

  defp answer({:ok, :timed_out}, _tool_input, _conversation_id),
    do: deny("No answer in the assistant sidebar within #{Permissions.timeout_minutes()} minutes")

  defp answer({:error, :pending}, _tool_input, conversation_id) do
    Logger.warning(
      "Assistant permission for conversation #{conversation_id} refused: another request is pending"
    )

    deny("Another permission request is pending in the assistant sidebar")
  end

  defp answer({:error, reason}, _tool_input, conversation_id) do
    Logger.error(
      "Assistant permission for conversation #{conversation_id} failed: #{inspect(reason)}"
    )

    deny("The assistant sidebar could not ask the user, so the tool was not allowed")
  end

  defp deny(message), do: %{"behavior" => "deny", "message" => message}
end
