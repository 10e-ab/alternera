defmodule AlterneraProxy.Assistant.Attachment do
  @moduledoc """
  A file the user attached to a message to the assistant (pasted, dropped
  or picked): an image, a PDF or a text file. Its bytes are kept here so the
  transcript can offer it again (`AlterneraProxyWeb.AssistantAttachmentController`)
  after the turn that sent it to the model.

  The `:user` row that carried it lists it in its `attachments` metadata
  (`Assistant.Message`); the bytes live here, apart, so reading a
  transcript never loads them. Goes with its conversation (`on_delete:
  :delete`). Written only by the conversation's server (the system actor);
  the conversation's user may read their own.

  `AlterneraProxy.Assistant.Attachments` decides the kind, checks the
  format and the size, and builds what each backend is sent.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "assistant_attachments"
    repo AlterneraProxy.Repo

    references do
      reference :conversation, on_delete: :delete
    end

    custom_indexes do
      index [:conversation_id]
    end
  end

  code_interface do
    domain AlterneraProxy.Assistant
    define :store
  end

  actions do
    defaults [:read]

    create :store do
      description "Keep a file the user attached to a message in a conversation."
      primary? true
      accept [:conversation_id, :kind, :media_type, :name, :data]

      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :data) do
          data when is_binary(data) ->
            Ash.Changeset.force_change_attribute(changeset, :size, byte_size(data))

          _other ->
            changeset
        end
      end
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

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:image, :pdf, :text]

      description "How the model is sent it: an image or a PDF as the provider's own block, a text file as text in the message."
    end

    attribute :media_type, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
      description "The file's media type as `Assistant.Attachments` settled it."
    end

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
      description "The file name: the browser's, or one made up for a pasted screenshot."
    end

    attribute :data, :binary do
      allow_nil? false
      public? true
      description "The file's bytes."
    end

    attribute :size, :integer do
      allow_nil? false
      public? true
      description "The file's size in bytes."
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :conversation, AlterneraProxy.Assistant.Conversation do
      allow_nil? false
      public? true
    end
  end
end
