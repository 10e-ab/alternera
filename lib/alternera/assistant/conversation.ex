defmodule Alternera.Assistant.Conversation do
  @moduledoc """
  One chat with the assistant (spec 057). Installation-wide, with no
  `multitenancy` block: a conversation belongs to a user and WORKS IN a
  tenant, which changes when the user switches tenant (`:switch_tenant`; the
  conversation's server re-mints the conversation key around it).

  Conversations are personal. A user may start one in a tenant whose rule
  lets them use the assistant (`Assistant.Checks.MayUse`), on a backend
  offered to them there (`Validations.Available`, which also checks the
  installation's switch and the `:assistant` feature gate); there is
  deliberately no `SuperAdminCheck` bypass, so even a licensed super admin
  cannot read another's. The system actor, used by the conversation's
  server and the retention sweep, bypasses the policies.

  `model` is the model the conversation's agent uses (nil: the backend's
  default); `:set_model` changes it between turns and does not validate the
  value, the caller checks it against the backend's allowed list. `effort`
  is its reasoning level the same way (nil: the installation's default;
  `:set_effort`, checked against `Assistant.Backends.efforts/1`).

  `intake_id` is the intake the conversation was opened on, when it was
  (spec 071): a real reference, set at start, so what the conversation
  creates is linked to that intake and its turns can later be summed per
  intake. Deleting the intake clears it.

  `last_used_at` is the retention key: `read :stale` lists conversations
  untouched for longer than the installation's retention.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "assistant_conversations"
    repo Alternera.Repo

    references do
      reference :user, on_delete: :delete
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :nilify
    end

    custom_indexes do
      index [:user_id, :last_used_at]
    end
  end

  code_interface do
    domain Alternera.Assistant
    define :start
    define :touch
    define :set_title
    define :set_agent_session
    define :set_model
    define :set_effort
    define :set_permission_mode
    define :attach_intake
    define :switch_tenant
    define :count_turn
    define :mine
    define :stale, args: [:cutoff]
    define :destroy
  end

  actions do
    defaults [:read]

    create :start do
      description "Start a conversation working in a tenant, for the acting user."
      primary? true
      accept [:tenant_id, :backend, :intake_id]

      change relate_actor(:user)
      validate one_of(:backend, ["claude_code", "anthropic_api", "openai_api"])
      validate Alternera.Assistant.Validations.Available
    end

    update :touch do
      description "Record that the conversation was just used (a turn started or the sidebar opened)."
      require_atomic? false
      accept []
      change set_attribute(:last_used_at, &DateTime.utc_now/0)
    end

    update :set_title do
      require_atomic? false
      accept [:title]
    end

    update :set_agent_session do
      description "Remember the agent-side session id, or clear it when the agent reports it unknown."
      require_atomic? false
      accept [:agent_session_id]
    end

    update :set_model do
      description "Choose the model the conversation's agent uses from the next turn; nil means the backend's default."
      require_atomic? false
      accept [:model]
    end

    update :set_effort do
      description "Choose the reasoning level the conversation's API backend uses from the next turn; nil means the installation's default."
      require_atomic? false
      accept [:effort]
    end

    update :set_permission_mode do
      description "Choose the permission mode the conversation's coding agent runs in from the next turn; nil means the default, which asks."
      require_atomic? false
      accept [:permission_mode]
    end

    update :attach_intake do
      description "Remember the intake the conversation is working on, when it had none: what it creates from then on is linked to that intake."
      require_atomic? false
      accept [:intake_id]
    end

    update :switch_tenant do
      require_atomic? false
      accept [:tenant_id]
    end

    update :count_turn do
      require_atomic? false
      accept []
      change atomic_update(:turns, expr(turns + 1))
    end

    read :mine do
      description "The acting user's conversations, most recently used first."
      filter expr(user_id == ^actor(:id))
      prepare build(sort: [last_used_at: :desc])
    end

    read :stale do
      description "Conversations last used before the cutoff (retention sweep)."
      argument :cutoff, :utc_datetime_usec, allow_nil?: false
      filter expr(last_used_at < ^arg(:cutoff))
    end

    destroy :destroy do
      primary? true
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # The tenant's rule of who may use the assistant (a super admin always
    # may). Not through `SuperAdminCheck`: that is licensed, and this gate
    # is `:assistant`.
    policy action_type(:create) do
      authorize_if Alternera.Assistant.Checks.MayUse
    end

    policy action_type([:read, :update, :destroy]) do
      authorize_if expr(user_id == ^actor(:id))
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :title, :string do
      allow_nil? true
      public? true
      constraints max_length: 120
      description "Short name of the conversation; the first message, shortened, until set."
    end

    attribute :backend, :string do
      allow_nil? false
      default "claude_code"
      public? true

      description "The assistant backend this conversation runs on; fixed when it starts, since an agent session cannot move to another backend."
    end

    attribute :model, :string do
      allow_nil? true
      public? true

      description "The model this conversation's agent uses, chosen in the sidebar; nil means the backend's default. It may change between turns."
    end

    attribute :effort, :string do
      allow_nil? true
      public? true

      description "The reasoning level this conversation's API backend uses, chosen in the sidebar; nil means the installation's default. It may change between turns."
    end

    attribute :permission_mode, :string do
      allow_nil? true
      public? true

      description "The permission mode this conversation's coding agent runs in, chosen in the sidebar; nil means the default, which asks. It may change between turns."
    end

    attribute :agent_session_id, :string do
      allow_nil? true
      description "The coding agent's own session id, minted on the first turn and resumed after."
    end

    attribute :last_used_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
      description "When a turn last started or the sidebar last opened the conversation."
    end

    attribute :turns, :integer do
      allow_nil? false
      default 0
      public? true
      description "Number of completed turns."
    end

    timestamps()
  end

  relationships do
    belongs_to :user, Alternera.Accounts.User do
      allow_nil? false
      attribute_writable? false
      public? true
    end

    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    # The intake the conversation was opened on (spec 071, FR-017): what it
    # creates is linked to the intake, and its turns' time and cost
    # (`Message.stats`) can be summed per intake and per intake type.
    belongs_to :intake, Alternera.Intakes.Intake do
      allow_nil? true
      public? true
      attribute_writable? true
    end

    has_many :messages, Alternera.Assistant.Message do
      destination_attribute :conversation_id
    end

    has_one :api_key, Alternera.Accounts.ApiKey do
      destination_attribute :conversation_id
    end
  end
end
