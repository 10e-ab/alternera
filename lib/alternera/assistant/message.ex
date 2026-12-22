defmodule Alternera.Assistant.Message do
  @moduledoc """
  One row per event of a conversation's transcript (spec 057): what the user
  said, what the assistant said, a tool call and its result, a permission
  card and its answer, a form proposal (spec 058: `tool_name` is the form,
  `result_preview` its label, `text` one `field: old → new` line per field,
  `input_summary` the link's `assistant_fill` value), the end of a turn, an
  error, a notice, a separator where the user cleared the agent's context
  (`:context_cleared`, no text). Ordered by `seq` within the conversation.

  Written only by the conversation's server (the system actor); a user may
  read the rows of their own conversations. Tool results are stored exactly as
  the agent received them, already masked per the conversation key's scope;
  nothing here un-masks them.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "assistant_messages"
    repo Alternera.Repo

    references do
      reference :conversation, on_delete: :delete
    end
  end

  code_interface do
    domain Alternera.Assistant
    define :append
    define :finish_tool
    define :resolve_permission
    define :mark_opened
    define :for_conversation, args: [:id]
    define :history
  end

  actions do
    defaults [:read]

    create :append do
      description "Add the next row to a conversation's transcript; `seq` is assigned unless given."
      primary? true

      accept [
        :conversation_id,
        :turn_id,
        :seq,
        :kind,
        :text,
        :tool_name,
        :tool_use_id,
        :input_summary,
        :input_preview,
        :result_preview,
        :result_size,
        :is_error,
        :outcome,
        :stats,
        :place,
        :attachments
      ]

      change Alternera.Assistant.Changes.AssignSeq
    end

    update :finish_tool do
      description "Fill in a tool call's result."
      require_atomic? false
      accept [:result_preview, :result_size, :is_error]
    end

    update :resolve_permission do
      description "Record how a permission card was answered."
      require_atomic? false
      accept [:outcome, :result_preview]
    end

    update :mark_opened do
      description "Record that the user opened a form proposal (spec 058): it opens once."
      require_atomic? false
      change set_attribute(:outcome, :opened)
    end

    read :for_conversation do
      description "A conversation's rows in transcript order."
      argument :id, :uuid, allow_nil?: false
      filter expr(conversation_id == ^arg(:id))
      prepare build(sort: [seq: :asc])
    end

    read :history do
      description "The actor's own messages with text, newest first, across all their conversations: the sidebar message box's Up/Down history."
      filter expr(kind == :user and not is_nil(text) and conversation.user_id == ^actor(:id))
      prepare build(sort: [inserted_at: :desc, seq: :desc], limit: 200)
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if relates_to_actor_via([:conversation, :user])
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :turn_id, :uuid do
      allow_nil? true
      public? true
      description "Groups the rows of one turn, from the user's message to the result."
    end

    attribute :seq, :integer do
      allow_nil? false
      public? true
      description "Position in the conversation, increasing from 1."
    end

    attribute :kind, :atom do
      allow_nil? false
      public? true

      constraints one_of: [
                    :user,
                    :assistant,
                    :tool_call,
                    :permission,
                    :proposal,
                    :result,
                    :error,
                    :system,
                    :context_cleared
                  ]

      description "What the row is: a user or assistant message, a tool call, a permission card, a form proposal, a turn result, an error, a notice or a context-cleared separator (no text)."
    end

    attribute :text, :string do
      allow_nil? true
      public? true
      constraints trim?: false, allow_empty?: true
      description "Message text, the error reason, or the notice."
    end

    attribute :tool_name, :string do
      allow_nil? true
      public? true
      description "The tool a tool-call or permission row is about."
    end

    attribute :tool_use_id, :string do
      allow_nil? true
      public? true
      description "Links a tool call's start to its finish."
    end

    attribute :input_summary, :string do
      allow_nil? true
      public? true
      constraints max_length: 2048

      description "The target of a tool call (path, command or URL) or the first keys of its input; never a body."
    end

    attribute :input_preview, :string do
      allow_nil? true
      public? true
      constraints max_length: 2048

      description "A tool call's input as the agent sent it, indented JSON cut to the card's preview length; for a picture proposal, the page its card opens."
    end

    attribute :result_preview, :string do
      allow_nil? true
      public? true
      constraints max_length: 2048
      description "The tool result as the card shows it, or the answer to a permission card."
    end

    attribute :result_size, :integer do
      allow_nil? true
      public? true
      description "Full size of a tool result in bytes."
    end

    attribute :is_error, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether the tool call or turn ended in an error."
    end

    attribute :outcome, :atom do
      allow_nil? true
      public? true

      constraints one_of: [
                    :pending,
                    :allowed,
                    :denied,
                    :timed_out,
                    :success,
                    :error_max_turns,
                    :error_during_execution,
                    :stopped,
                    :no_result,
                    :opened
                  ]

      description "A permission row's state, a form proposal the user opened, or how a turn ended."
    end

    attribute :stats, :map do
      allow_nil? true
      public? true
      description "A result row's duration, turn count, cost and token usage."
    end

    attribute :place, :string do
      allow_nil? true
      public? true
      constraints max_length: 300

      description "A user message's place: where in an editor the user was when they sent it, as the chip above the message box named it (`PageContext.place_label/1`)."
    end

    attribute :attachments, {:array, :map} do
      allow_nil? true
      public? true

      description "A user message's attached files, in the order sent: `id` (an `Assistant.Attachment`), `kind`, `media_type`, `name` and `size`; never the bytes."
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :conversation, Alternera.Assistant.Conversation do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :seq_in_conversation, [:conversation_id, :seq]
  end
end
