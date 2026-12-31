defmodule Alternera.Assistant do
  @moduledoc """
  The assistant sidebar (feature 057): a user chats with a model — the coding
  agent installed on the proxy's machine, or a model API — which works
  through the proxy's own MCP tools with the user's role in the tenant.

  This domain holds what is persisted: `Assistant.Conversation` (one per chat,
  personal to its user), `Assistant.Message` (one row per transcript event),
  `Assistant.Attachment` (a file a user's message carried)
  `Assistant.TenantSettings` (a tenant's switch, who may use it, and its
  own API backends and notes; every save is kept as a
  `TenantSettings.Version`) and `Assistant.ContextOverride` (a tenant's own
  text for a part of what the model reads, resolved by
  `Assistant.ContextOverrides`). Detection of the agent and the licensing gate are
  `Assistant.Availability`; who may use it where, on which backend, is
  `Assistant.Access`; the conversation's API key is
  `Assistant.ConversationKey`.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Alternera,
      Alternera.{
        Alerts,
        Editing,
        ExportImport,
        Intakes,
        Observatory,
        Pipelines,
        Proxy,
        SSL,
        Specs,
        Testing,
        Work
      }
    ],
    exports: :all

  use Ash.Domain,
    validate_config_inclusion?: false,
    extensions: [AshPaperTrail.Domain]

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource Alternera.Assistant.Conversation
    resource Alternera.Assistant.Message
    resource Alternera.Assistant.Attachment
    resource Alternera.Assistant.TenantSettings
    resource Alternera.Assistant.ContextOverride
    resource Alternera.Assistant.ContextSwitch
    resource Alternera.Assistant.GuideTopic
    resource Alternera.Assistant.PluginNote
  end
end
