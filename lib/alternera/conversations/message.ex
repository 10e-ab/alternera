defmodule Alternera.Conversations.Message do
  @moduledoc """
  One message about a request, a system or a person (exactly one of
  `intake_id`, `system_id`, `person_id`), and where it came from (`kind`):

    * `:note`: written here, in Alternera.
    * `:question`: a question written here, for the requester.
    * `:mail`: a mail someone pasted or forwarded; `subject`, and who
      forwarded it in `forwarded_by`.
    * `:chat`: a chat excerpt someone pasted, or what someone said in a chat.
    * `:call`, `:meeting`: what someone said on a call or in a meeting,
      written down here by a member.
    * `:pasted`: the text a request was started from.
    * `:assistant`: the assistant's own word, written by a conversation's key.

  Who said it is `author_name` (always, as shown), with `author_person_id`
  when that is someone in People and `author_user_id` when it was typed
  here by a user. `said_at` is when it was said (a mail's date), which may
  be before it was added. When a member writes down what someone else said
  (a call, a meeting, a chat, a pasted mail), `author_name` is that person
  and `recorded_by` the member (`Changes.DefaultAuthor`); `copy_sent_to` is
  the address a copy went to, so the person could correct it, and
  `copy_sent_at` when (`Threads.record_said/5`).

  A comment on a task is a message in the conversation the task belongs
  to (its request's, else its system's) carrying `task_id`; a reply to
  one carries the comment it answers as `reply_to_id` (`Work.Tasks.comment/4`).
  A message outlives its task and the comment it answers: both are
  cleared, not the message.

  `suggestions` are the assistant's proposed changes to the request a
  message is on: `%{"id", "answer", "value", "reason", "state"}`, `state`
  `open`, `applied` or `dismissed` (`Changes.NormalizeSuggestions`). Only a
  message on a request takes them.

  Every member of the tenant reads every message and adds one; its author
  or a tenant admin deletes it. A key is held to its own role.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Conversations,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    notifiers: [Alternera.Conversations.ChangedNotifier]

  alias Alternera.Conversations.Changes
  alias Alternera.Conversations.Validations

  @kinds [:note, :question, :mail, :chat, :call, :meeting, :pasted, :assistant]
  @members [:tenant_admin, :developer, :log_viewer]
  # Who may mail a person a copy: a log viewer may record what was said,
  # not mail an outsider in the tenant's name.
  @copy_senders [:tenant_admin, :developer]

  postgres do
    table "conversation_messages"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :delete
      reference :system, on_delete: :delete
      reference :person, on_delete: :delete
      reference :author_person, on_delete: :nilify
      reference :author_user, on_delete: :nilify
      reference :task, on_delete: :nilify
      reference :reply_to, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :intake_id]
      index [:tenant_id, :system_id]
      index [:tenant_id, :person_id]
      index [:tenant_id, :author_person_id]
      index [:tenant_id, :task_id]
      # Deleting a message clears `reply_to_id` on its replies: found here,
      # not by a scan of every message.
      index [:reply_to_id], all_tenants?: true

      # The hourly copy limit (`Threads`) counts a member's copies across
      # every tenant.
      index [:author_user_id, :copy_sent_at],
        where: "copy_sent_to IS NOT NULL",
        all_tenants?: true

      # The hourly limit per person counts the copies to one address
      # across every tenant.
      index ["lower(copy_sent_to)", :copy_sent_at],
        name: "conversation_messages_copy_recipient_index",
        where: "copy_sent_to IS NOT NULL",
        all_tenants?: true
    end
  end

  json_api do
    type "message"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/messages"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "What was said about requests, systems and people, the oldest first."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [said_at: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :add do
      description "Add a message to a request, a system or a person."
      primary? true

      accept [
        :intake_id,
        :system_id,
        :person_id,
        :kind,
        :author_name,
        :author_person_id,
        :subject,
        :body,
        :said_at,
        :forwarded_by,
        :task_id,
        :reply_to_id
      ]

      change {Alternera.Intakes.Changes.SetActorUser, attribute: :author_user_id}
      change Changes.DefaultAuthor
      change Changes.MailPeople
      validate Validations.OneSubject
      validate Validations.SameThread
    end

    create :import do
      description "Recreate a message from an export, as it was."

      accept [
        :intake_id,
        :system_id,
        :person_id,
        :kind,
        :author_name,
        :author_person_id,
        :subject,
        :body,
        :said_at,
        :forwarded_by,
        :recorded_by,
        :copy_sent_to,
        :copy_sent_at,
        :suggestions,
        :task_id,
        :reply_to_id,
        :author_user_id,
        :inserted_at
      ]

      change Changes.NormalizeSuggestions
      validate Validations.OneSubject
    end

    update :import_update do
      description "Bring a message the tenant already has up to the one in an export (the system actor only)."

      accept [
        :kind,
        :author_name,
        :author_person_id,
        :subject,
        :body,
        :said_at,
        :forwarded_by,
        :recorded_by,
        :copy_sent_to,
        :copy_sent_at,
        :suggestions,
        :author_user_id
      ]

      require_atomic? false
      change Changes.NormalizeSuggestions
    end

    update :suggest do
      description "Attach the assistant's suggested answers to a message on a request."
      require_atomic? false
      argument :add, {:array, :map}, allow_nil?: false

      validate present(:intake_id),
        message: "only a message on a request takes suggestions"

      change Changes.AddSuggestions
    end

    update :copy_sent do
      description "Note the address a copy of the message was mailed to."
      accept [:copy_sent_to, :copy_sent_at]
    end

    action :may_copy, :boolean do
      description "Whether the actor may mail a person a copy of what they said."
      run fn _input, _context -> {:ok, true} end
    end

    update :settle do
      description "Mark one suggestion applied or dismissed."
      require_atomic? false
      argument :suggestion_id, :string, allow_nil?: false
      argument :state, :atom, allow_nil?: false, constraints: [one_of: [:applied, :dismissed]]
      change Changes.SettleSuggestion
    end

    destroy :delete do
      primary? true
      require_atomic? false
      validate Validations.CopyHeld
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action([:add, :suggest, :settle]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: @members}
    end

    policy action([:import, :import_update]) do
      forbid_if always()
    end

    # Set only by `Threads` (authorize? false): a member who could clear
    # their own copies could reset the hourly copy limit.
    policy action(:copy_sent) do
      forbid_if always()
    end

    policy action(:may_copy) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @copy_senders}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: @copy_senders}
    end

    # Their own, any member; anyone's, a tenant admin.
    policy action(:delete) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}

      authorize_if expr(
                     author_user_id == ^actor(:id) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )

      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end
  end

  changes do
    change {Alternera.Changes.TouchParent,
            parents: [
              {Alternera.Intakes.Intake, :intake_id},
              {Alternera.Landscape.ExternalSystem, :system_id},
              {Alternera.Landscape.Person, :person_id}
            ]},
           on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :kind, :atom do
      allow_nil? false
      public? true
      default :note
      constraints one_of: @kinds

      description "Where it came from: note, question, mail, chat, call, meeting, pasted (what a request was started from) or assistant."
    end

    attribute :author_name, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
      description "Who said it, as shown."
    end

    attribute :subject, :string do
      public? true
      constraints max_length: 300
      description "A mail's subject line."
    end

    attribute :body, :string do
      allow_nil? false
      public? true
      constraints max_length: 100_000, trim?: true, allow_empty?: false
      description "What was said, as plain text."
    end

    attribute :said_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      default &DateTime.utc_now/0
      description "When it was said; a mail's date."
    end

    attribute :forwarded_by, :string do
      public? true
      constraints max_length: 200
      description "Who forwarded a mail, when someone did."
    end

    attribute :recorded_by, :string do
      public? true
      constraints max_length: 200

      description "The member who wrote down what someone else said, when it was not their own word."
    end

    attribute :copy_sent_to, :string do
      public? true
      constraints max_length: 320

      description "The address a copy was mailed to, so the person could correct what was written in their name."
    end

    attribute :copy_sent_at, :utc_datetime_usec do
      public? true
      description "When the copy was mailed; the hourly copy limit counts by it."
    end

    attribute :suggestions, {:array, :map} do
      allow_nil? false
      public? true
      default []

      description "The assistant's suggested answers: id, answer, value, reason, state (open, applied, dismissed)."
    end

    create_timestamp :inserted_at, writable?: true, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake, Alternera.Intakes.Intake, public?: true
    belongs_to :system, Alternera.Landscape.ExternalSystem, public?: true
    belongs_to :person, Alternera.Landscape.Person, public?: true
    belongs_to :author_person, Alternera.Landscape.Person, public?: true
    belongs_to :author_user, Alternera.Accounts.User, public?: true

    belongs_to :task, Alternera.Work.Task do
      public? true
      description "The task a comment is on."
    end

    belongs_to :reply_to, __MODULE__ do
      public? true
      description "The comment on a task this one answers."
    end
  end

  @doc "The kinds a message has."
  def kinds, do: @kinds
end
