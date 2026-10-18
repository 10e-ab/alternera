defmodule ReactiveProxy.Assistant do
  @moduledoc """
  The assistant sidebar (feature 057): a super admin chats with the coding
  agent installed on the proxy's machine, which works through the proxy's own
  MCP tools.

  This domain holds what is persisted: `Assistant.Conversation` (one per chat,
  personal to its user) and `Assistant.Message` (one row per transcript
  event). Detection of the agent and the licensing gate are
  `Assistant.Availability`; the conversation's API key is
  `Assistant.ConversationKey`.
  """

  use Ash.Domain,
    validate_config_inclusion?: false

  resources do
    resource ReactiveProxy.Assistant.Conversation
    resource ReactiveProxy.Assistant.Message
  end
end
