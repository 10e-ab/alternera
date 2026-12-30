defmodule Alternera.Mcp.AssistantTools do
  @moduledoc """
  The assistant's permission-prompt tool (spec 057): the coding agent calls
  `assistant_permission` before a built-in tool that writes or runs
  something (`--permission-prompt-tool mcp__alternera__assistant_permission`),
  and the call blocks until the user answers the card in the sidebar or
  the card times out (`Alternera.Assistant.Permissions`, 600 s).

  Only a conversation key may call it; `AlterneraWeb.Plugs.McpNormalizeInput`
  hides it from every other key, gates it on the `:assistant` feature and
  reshapes the agent's call (`{tool_name, input, tool_use_id}` at the top
  level, where AshAi expects `input` to hold the action's arguments: the
  agent's own `input` arrives here as `tool_input`).

  The answer is the map the agent expects, sent as the tool's JSON text:
  `%{"behavior" => "allow", "updatedInput" => input}` or
  `%{"behavior" => "deny", "message" => why}`; an answered `AskUserQuestion`
  is allowed with the user's picks added to its input as `answers`, the
  question's text to the picked labels (comma-separated when several), the
  shape the agent reads. Every failure on our side
  is a deny, so the agent never runs a tool nobody approved.

  `propose_form_values` (spec 058, R4) prepares a change to one of the
  tenant's settings forms for the user to check and save. It is checked by
  `Alternera.Assistant.UiForms`, stored by the conversation's server as
  a `:proposal` row with a link that opens the form filled in, and answered
  at once: nothing is written and nothing waits for the browser. Like
  `assistant_permission` it is for conversation keys only and gated on
  `:assistant`.

  `propose_picture` prepares a system's or a person's picture the same
  way (`Alternera.Mcp.PictureProposal`): its card opens the record's
  page with the picture dialog filled in, an attached image is cropped by
  the user's browser there, and the user saves it. It is for conversation
  keys only, so only the assistant in the browser can use it.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.Tenant
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.PermissionCard
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.UiForms
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.PictureProposal
  alias Alternera.Settings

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
        # The card and the call get the same term; an input no card can show
        # goes on as it is and is refused by the conversation.
        tool_input =
          case PermissionCard.call_input(
                 input.arguments.tool_name,
                 input.arguments.tool_input || %{}
               ) do
            {:ok, tool_input} -> tool_input
            :error -> input.arguments.tool_input
          end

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

    action :propose_form_values, :map do
      description """
      Prepares a change to one of the tenant's settings forms for the user to
      check and save. Nothing is saved: the sidebar shows the change, old to
      new per field, with a button that opens the form filled in; the user
      saves it with the form's own Save. Use it instead of the update_tenant_*
      tools when the user should see the change in the form. Fields the
      assistant may not fill are refused in the answer.
      """

      argument :form, :string,
        allow_nil?: false,
        description:
          "The form: tenant_settings.basic, tenant_settings.proxy, " <>
            "tenant_settings.rate_limits, tenant_settings.pool_tuning, " <>
            "tenant_settings.storage_tuning, tenant_settings.monitor, " <>
            "tenant_settings.tree_views or tenant_settings.file_storage."

      argument :fields, :map,
        allow_nil?: false,
        description:
          "The values to put in the form, by setting name as get_tenant_settings names " <>
            "them, e.g. {\"rate_limit_http_per_second\": 50}."

      run fn input, context ->
        case ApiKey.from_actor(context.actor) do
          %{conversation_id: conversation_id, tenant_id: tenant_id}
          when is_binary(conversation_id) ->
            propose(conversation_id, tenant_id, input.arguments.form, input.arguments.fields)

          _other ->
            message = "propose_form_values is only for the assistant's own key"
            ErrorLog.log("propose_form_values", message)
            {:error, message}
        end
      end
    end

    action :propose_picture, :map do
      description "Prepares a system's or person's picture; the user saves it in its dialog."

      argument :owner, :string, allow_nil?: false, description: "system or person"

      argument :record, :string,
        allow_nil?: false,
        description: "A system's key or id, a person's id or name"

      argument :kind, :string, description: "initials, icon (systems) or image"
      argument :letters, :string, description: "A system's initials, up to 3"
      argument :icon, :string, description: "A system's icon (a wrong one lists them)"
      argument :colour, :string, description: "Background colour (a wrong one lists them)"

      argument :image, :string,
        description: "\"latest\" or the name of an image the user attached; the browser crops it"

      run fn input, context ->
        case ApiKey.from_actor(context.actor) do
          %{conversation_id: conversation_id, tenant_id: tenant_id}
          when is_binary(conversation_id) ->
            args = Map.new(input.arguments, fn {key, value} -> {Atom.to_string(key), value} end)
            propose_picture(conversation_id, tenant_id, context.actor, args)

          _other ->
            message = "propose_picture is only for the assistant's own key"
            ErrorLog.log("propose_picture", message)
            {:error, message}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:assistant_permission, :propose_form_values, :propose_picture]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end
  end

  # The proposal is checked against the tenant as it is now, read for the
  # key's own tenant (the key is pinned to it), and stored by the
  # conversation's running server: a call outside a turn finds none.
  defp propose(conversation_id, tenant_id, form, fields) do
    with {:ok, tenant} <- Ash.get(Tenant, tenant_id, tenant: tenant_id, authorize?: false),
         level = Settings.get_assistant_data_access(tenant_id),
         {:ok, prepared} <- UiForms.prepare(form, fields || %{}, tenant, level),
         server when is_pid(server) <- Conversations.lookup(conversation_id),
         {:ok, _proposal_id} <- ConversationServer.propose(server, prepared) do
      {:ok,
       %{
         "proposed" => Enum.map(prepared.changes, & &1.field),
         "refused" => Map.new(prepared.refused),
         "note" =>
           "The sidebar shows the change with a button that opens the " <>
             "#{prepared.label} form filled in. Nothing is saved until the user saves the form."
       }}
    else
      {:error, :not_stored} ->
        Logger.error(
          "Assistant proposal for conversation #{conversation_id} failed: its row was not stored"
        )

        {:error, "The proposal could not be stored."}

      {:error, reason} when is_binary(reason) ->
        Logger.warning("Assistant proposal for #{inspect(form)} refused: #{reason}")
        {:error, reason}

      nil ->
        Logger.error(
          "Assistant proposal for conversation #{conversation_id}: its server is not running"
        )

        {:error, "The assistant's conversation is not running; nothing was proposed."}

      {:error, reason} ->
        Logger.error(
          "Assistant proposal for conversation #{conversation_id} failed: #{inspect(reason)}"
        )

        {:error, "The proposal could not be stored."}
    end
  end

  # Checked as the user (`PictureProposal`), stored by the conversation's
  # running server like a form proposal; nothing is saved and no image is
  # read: the card opens the record's page, where the browser does both.
  defp propose_picture(conversation_id, tenant_id, actor, args) do
    with {:ok, prepared} <- PictureProposal.prepare(conversation_id, tenant_id, actor, args),
         server when is_pid(server) <- Conversations.lookup(conversation_id),
         {:ok, _proposal_id} <- ConversationServer.propose(server, prepared) do
      {:ok,
       %{
         "proposed" => Enum.map(prepared.changes, & &1.field),
         "note" =>
           "The sidebar shows the change with a button that opens the picture of " <>
             "#{String.replace_prefix(prepared.label, "Picture of ", "")} filled in. " <>
             "Nothing is saved until the user saves it there" <>
             if(prepared.values["attachment_id"],
               do: "; the user's browser crops the image to a square first.",
               else: "."
             )
       }}
    else
      {:error, :not_stored} ->
        Logger.error(
          "Assistant picture proposal for conversation #{conversation_id} failed: its row was not stored"
        )

        {:error, "The proposal could not be stored."}

      {:error, reason} when is_binary(reason) ->
        Logger.warning("Assistant picture proposal refused: #{reason}")
        {:error, "Nothing was proposed: #{reason}."}

      nil ->
        Logger.error(
          "Assistant picture proposal for conversation #{conversation_id}: its server is not running"
        )

        {:error, "The assistant's conversation is not running; nothing was proposed."}

      {:error, reason} ->
        Logger.error(
          "Assistant picture proposal for conversation #{conversation_id} failed: #{inspect(reason)}"
        )

        {:error, "The proposal could not be stored."}
    end
  end

  defp answer({:ok, :allowed}, tool_input, _conversation_id),
    do: %{"behavior" => "allow", "updatedInput" => tool_input}

  # AskUserQuestion: the user's picks go to the tool as its `answers`.
  defp answer({:ok, {:answered, answers}}, tool_input, _conversation_id),
    do: %{"behavior" => "allow", "updatedInput" => Map.put(tool_input, "answers", answers)}

  defp answer({:ok, :denied}, _tool_input, _conversation_id),
    do: deny("Denied in the assistant sidebar")

  defp answer({:ok, {:refused, message}}, _tool_input, _conversation_id), do: deny(message)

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
