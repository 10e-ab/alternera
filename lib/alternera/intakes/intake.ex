defmodule Alternera.Intakes.Intake do
  @moduledoc """
  One intake (spec 071): a request filled in against a version of an intake
  type, its status in `Intakes.Flow`, who asked (`requester`) and who builds
  it (`assignee`).

  `answers` is the document (`Intakes.Answers`): field key to value, pinned
  to `intake_type_version`, which never changes, so a later version of the
  form neither alters nor invalidates it. `search_text` and `system_ids`
  are derived from the title and answers on every write
  (`Changes.DeriveAnswers`): the list searches the first through a trigram
  index and filters by referenced system through a GIN index on the second.

  ## Who may do what (FR-010)

  Every member of the tenant (tenant admin, developer, log viewer) reads
  every intake, starts one (`:start`, as its requester), and edits and
  submits their own (`:edit`, `:submit`). A tenant admin or a developer also edits
  anyone's, moves an intake along the flow (`:transition`), assigns a
  builder (`:assign`) and deletes. A requester may delete their own draft.

  ## History and versions

  The answers are never locked. Before the first submit the request is a
  draft written directly (`:edit`). After it, every change is written at
  once and kept in the request's history (`:apply_version`, through
  `Intakes.Versions.write/4`), whoever makes it: the requester, the
  builder, a tenant admin, a developer or the assistant for one of them, in any
  status. `version` is the newest revision's number (1 is the first
  submit), `decision_version` the newest revision that changed something
  the deciders decided about (a yes counts only from it on,
  `Intakes.Owners`), and `built_version` the revision it was built as of.
  These numbers are internal. The one people see is `build_number`: the
  version a build stamps, 1 at the first build and one more at each
  build after it.

  ## A request that changes a spec

  A request may name one spec (`spec_id`). `Changes.CopyFromSpec` then
  starts it with the spec's systems, flows and data rows and keeps them as
  `spec_base`; a move to `:built` writes what the request changed into the
  spec in the same transaction (`Changes.LandInSpec`,
  `Alternera.Specs.Library.apply_change/6`). A request without a spec is
  untouched by both. The spec deleted, the request stays with no spec.

  An API key is held to its own role: a key below developer acts as its
  holder only for their own intakes, even when the holder is a tenant admin
  (`Checks.ViaApiKey` stops the session-membership path for keys).

  Every action but `:start` and `:edit` on a draft adds to the intake's
  history (`IntakeEvent`); `expected_updated_at` refuses a stale `:edit`
  or `:submit` ("the intake changed since you opened it").
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Intakes,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias Alternera.Intakes.Changes
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Validations

  postgres do
    table "intakes"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake_type, on_delete: :delete
      reference :intake_type_version, on_delete: :delete
      reference :requester, on_delete: :nilify
      reference :assignee, on_delete: :nilify
      reference :spec, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :status]
      index [:system_ids], using: "GIN", all_tenants?: true
    end

    custom_statements do
      # `search_text` is lower case; the list searches it with LIKE '%…%',
      # which a trigram index serves (pg_trgm is installed by
      # 20250817091545_add_full_text_search_support).
      statement :intakes_search_text_trgm do
        up "CREATE INDEX IF NOT EXISTS intakes_search_text_trgm_idx ON intakes USING gin (search_text gin_trgm_ops)"
        down "DROP INDEX IF EXISTS intakes_search_text_trgm_idx"
      end
    end
  end

  json_api do
    type "request"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/requests"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The tenant's requests, the newest first."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [inserted_at: :desc, id: :desc])
      prepare {Alternera.Preparations.UpdatedSince, field: :changed_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :start do
      description "Start an intake of an active type, as its requester; it starts as a draft."
      primary? true
      accept [:title, :intake_type_id, :answers, :description, :source_text, :spec_id]

      change Changes.StartIntake
      change Changes.CopyFromSpec
      change {Changes.SetActorUser, attribute: :requester_id}
      change Changes.DeriveAnswers
      change {Changes.RecordEvent, kind: :created}
    end

    create :ask do
      description "A guest's request (plan 072 phase 9), in their own words, sent straight to the team: submitted, with the text kept, the requester set and the systems it is about listed. The system actor only: `AlterneraWeb.GuestLive.Scope` checks the guest first."

      accept [:title, :intake_type_id, :source_text, :requester_id, :systems, :spec_id]

      change Changes.StartIntake
      change Changes.CopyFromSpec
      change Changes.DeriveAnswers
      change set_attribute(:status, :submitted)
      change set_attribute(:submitted_at, &DateTime.utc_now/0)
      change {Changes.RecordVersion, kind: :submit}
      change {Changes.RecordEvent, kind: :created}
      change Changes.MailPeople
    end

    create :import do
      description "An intake from an export, as it was (the system actor only)."

      accept [
        :title,
        :description,
        :source_text,
        :systems,
        :flows,
        :data_rows,
        :intake_type_id,
        :intake_type_version_id,
        :answers,
        :status,
        :requester_id,
        :assignee_id,
        :submitted_at,
        :review,
        :estimate,
        :decisions,
        :handover_draft,
        :yeses,
        :yes_waived,
        :checks,
        :version,
        :decision_version,
        :decision_changed_at,
        :built_version,
        :build_number,
        :spec_id,
        :spec_base
      ]

      validate Validations.ChecksShape
      change Changes.DeriveAnswers
    end

    update :import_update do
      description "Bring a request the tenant already has up to the one in an export (the system actor only): every field the `:import` create writes."

      accept [
        :title,
        :description,
        :source_text,
        :systems,
        :flows,
        :data_rows,
        :intake_type_id,
        :intake_type_version_id,
        :answers,
        :status,
        :requester_id,
        :assignee_id,
        :submitted_at,
        :review,
        :estimate,
        :decisions,
        :handover_draft,
        :yeses,
        :yes_waived,
        :checks,
        :version,
        :decision_version,
        :decision_changed_at,
        :built_version,
        :build_number,
        :spec_id,
        :spec_base
      ]

      require_atomic? false
      validate Validations.ChecksShape
      change Changes.DeriveAnswers
    end

    update :edit do
      description "Change the title and answers of a draft, before its first submit. After it, a change is written through `:apply_version` and kept in the history."
      accept [:title, :answers, :description, :systems, :flows, :data_rows, :answer_sources]
      require_atomic? false

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The intake's updated_at as last read; the save is refused if it changed since."
      end

      validate Validations.Editable
      validate Validations.ExpectedUpdatedAt
      change {Alternera.Editing.RecheckUpdatedAt, validation: Validations.ExpectedUpdatedAt}
      change Changes.NormalizeRows
      change Changes.DeriveAnswers
      change Changes.MarkDrafted
      change Changes.KeepSources
      change {Changes.RecordEvent, kind: :answers_changed}
    end

    update :submit do
      description "Submit a draft: every required field answered. The first submit makes version 1."
      accept [:title, :answers]
      require_atomic? false
      validate Alternera.Intakes.Validations.NotByAssistant

      argument :expected_updated_at, :utc_datetime_usec, allow_nil?: true
      argument :note, :string, allow_nil?: true, constraints: [max_length: 4000]

      validate Validations.Submittable
      validate Validations.ExpectedUpdatedAt
      change {Alternera.Editing.RecheckUpdatedAt, validation: Validations.ExpectedUpdatedAt}
      change Changes.DeriveAnswers
      change Changes.ValidateSubmission
      change set_attribute(:status, :submitted)
      change set_attribute(:submitted_at, &DateTime.utc_now/0)
      change {Changes.RecordVersion, kind: :submit}
      change {Changes.RecordEvent, kind: :status}
      change Changes.MailPeople
    end

    update :apply_version do
      description "Write a change of a submitted request and keep it in its history: an edit, an accepted suggestion or a coming change on its day (`Intakes.Versions.write/4`). The requester, the builder, a tenant admin, a developer or the assistant for one of them, in any status after the first submit."
      accept [:title, :answers, :description, :systems, :flows, :data_rows, :answer_sources]
      require_atomic? false

      argument :why, :string, allow_nil?: true, constraints: [max_length: 1000]
      argument :source, :map, allow_nil?: true
      argument :marks, :map, allow_nil?: true
      argument :coming_id, :uuid, allow_nil?: true

      validate Validations.Versioned
      change Changes.NormalizeRows
      change Changes.DeriveAnswers
      change Changes.KeepSources
      change {Changes.RecordVersion, kind: :change}
    end

    update :transition do
      description "Move an intake along the flow (a tenant admin or a developer), with an optional note."
      accept []
      require_atomic? false
      validate Alternera.Intakes.Validations.NotByAssistant

      argument :to, :atom do
        allow_nil? false
        constraints one_of: Flow.statuses()
      end

      argument :note, :string, allow_nil?: true, constraints: [max_length: 4000]

      validate Alternera.Intakes.Validations.OwnersSaidYes
      change Changes.Transition
      change Changes.StampBuilt
      change Changes.LandInSpec
      change {Changes.RecordEvent, kind: :status}
      change Changes.MailPeople
    end

    update :plan do
      description "The builder's work on a request (plan 072 phase 5): the review of each section, the flows, the estimate, what was decided while scoping, the owners' yeses, a reason to go on without one and what checks each line of What should happen. A tenant admin or the request's builder."

      accept [
        :review,
        :estimate,
        :decisions,
        :yeses,
        :yes_waived,
        :flows,
        :checks,
        :handover_draft
      ]

      require_atomic? false
      validate Validations.ChecksShape
      change Changes.NormalizeRows
    end

    update :assign do
      description "Assign the builder (a tenant admin or a developer); nil unassigns."
      accept [:assignee_id]
      require_atomic? false
      validate Alternera.Intakes.Validations.NotByAssistant

      change {Changes.RecordEvent, kind: :assigned}
    end

    destroy :destroy do
      primary? true
      require_atomic? false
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
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Any member starts one: the log viewer's first write in the product.
    policy action(:start) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :developer, :log_viewer]}

      authorize_if {Alternera.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([:import, :import_update, :ask]) do
      forbid_if always()
    end

    # Their own, any member; anyone's, a tenant admin or a developer; the
    # builder theirs.
    policy action([:edit, :submit, :apply_version]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :developer, :log_viewer]}

      authorize_if expr(
                     requester_id == ^actor(:id) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )

      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
      forbid_if Alternera.Intakes.Checks.ViaApiKey

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )

      # The builder plans the request they were given.
      authorize_if expr(
                     assignee_id == ^actor(:id) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )
    end

    # A requester deletes their own draft; a tenant admin or a developer any
    # intake.
    policy action_type(:destroy) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :developer, :log_viewer]}

      authorize_if expr(
                     status == :draft and requester_id == ^actor(:id) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )

      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
      forbid_if Alternera.Intakes.Checks.ViaApiKey

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end

    policy action(:plan) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
      forbid_if Alternera.Intakes.Checks.ViaApiKey

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end

    policy action([:transition, :assign]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end
  end

  validations do
    validate string_length(:title, min: 1, max: 200)
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :title, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
    end

    attribute :status, :atom do
      allow_nil? false
      default :draft
      public? true
      constraints one_of: Flow.statuses()

      description "draft, submitted, approved, in_progress, built or declined."
    end

    attribute :answers, :map do
      allow_nil? false
      default %{}
      public? true
      description "Field key to answer, against the intake's type version."
    end

    attribute :description, :string do
      allow_nil? true
      public? true
      constraints max_length: 1000
      description "One sentence under the title: what the request is for."
    end

    attribute :source_text, :string do
      allow_nil? true
      public? true
      constraints max_length: 50_000

      description "The text the request was started from (a paragraph or a pasted mail), as the requester gave it."
    end

    attribute :review, :map do
      allow_nil? false
      default %{}
      public? true

      description ~s[The builder's review: section key (request, systems, technical, example) to %{"state" => "checked" | "asked", "by", "at"}.]
    end

    attribute :estimate, :map do
      allow_nil? false
      default %{}
      public? true

      description "The builder's estimate: agent_hours, builder_hours and days until it runs in production, each a number."
    end

    attribute :handover_draft, :string do
      allow_nil? true
      public? true
      constraints max_length: 20_000

      description "The hand-over message to the requester as it is being written, in Markdown, by the builder or the assistant (plan_request's handover); sent and emptied by Hand over."
    end

    attribute :decisions, :string do
      allow_nil? true
      public? true
      constraints max_length: 20_000

      description "What was decided while scoping, as prose."
    end

    attribute :yeses, :map do
      allow_nil? false
      default %{}
      public? true

      description ~s[System id to the yes its decider gave: %{"by" => name, "at" => time, "note"}.]
    end

    attribute :yes_waived, :map do
      allow_nil? true
      public? true

      description ~s[Approved without an owner's yes: %{"reason", "by", "at"}; the owner is told.]
    end

    attribute :checks, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s[What checks each line of What should happen, for Hand over: %{"line", "test_ids", "note", "verdict", "holds"}. "line" is the line's text, "test_ids" the pipeline tests that check it, "note" what else checks it, "verdict" a written result and "holds" whether that result is a pass.]
    end

    attribute :answer_sources, :map do
      allow_nil? false
      default %{}
      public? true

      description "Answer key to the id of the message an answer was taken from (an applied suggestion); dropped when the answer is changed otherwise."
    end

    attribute :drafted_fields, {:array, :string} do
      allow_nil? false
      default []
      public? true

      description "What the assistant wrote and no person has changed since: answer keys and description, systems, flows, data_rows."
    end

    attribute :systems, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s[The systems in the request by registry id, each with its role: %{"id", "role"}, role sends, receives, sends_receives (both: the data comes from it and goes back to it), looked_up, between (a system in the middle that the data passes through on its way into or out of Alternera, such as a message queue) or other.]
    end

    attribute :flows, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s[What happens, flow by flow: %{"id", "starts_when", "name", "does", "from", "no_caller", "comes_through", "goes_through", "to", "pipeline_id"}. "from" and "to" are lists of the request's system ids (left out: every sender, every other system; empty: Alternera itself), "no_caller" "true" when nothing is known to start the flow (an operation offered that no system calls yet; "from" is then ignored), "comes_through" and "goes_through" the id of a system with role between that the flow passes on its way into or out of Alternera, and "pipeline_id" the pipeline that runs it once built (left out: planned).]
    end

    attribute :data_rows, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s[The data that moves: %{"id", "what", "from", "to", "sensitivity", "note"}; "id" is the row's own, kept across changes, as a flow's is.]
    end

    attribute :spec_base, :map do
      allow_nil? true
      public? true

      description ~s[For a request that changes a spec: the spec's "systems", "flows" and "data_rows" as they were when the request last met the spec (copied when it started, read again each time it was built), and under "request" the request's own three lists at that build. What the request changed is its rows against "request" (against the spec's while never built); what the spec changed since is the spec's rows against the three lists (`Alternera.Specs.Change`).]
    end

    attribute :search_text, :string do
      allow_nil? false
      default ""
      description "The title and answers as lower-case text, for the list's search."
    end

    attribute :system_ids, {:array, :uuid} do
      allow_nil? false
      default []
      public? true

      description "The systems the answers name in system fields, for the filter and a system's page."
    end

    attribute :version, :integer do
      allow_nil? false
      default 0
      public? true

      description "The newest revision's number (internal): 0 before the first submit, 1 after it, one more with each change kept in the history."
    end

    attribute :decision_version, :integer do
      allow_nil? false
      default 0
      public? true

      description "The newest revision that changed what the deciders decided about; a yes counts from it on."
    end

    attribute :decision_changed_at, :utc_datetime_usec do
      allow_nil? true
      public? true

      description "When the deciders were last asked for a yes (a change made their yes stale)."
    end

    attribute :built_version, :integer do
      allow_nil? true
      public? true
      description "The revision it was built as of, set when it is marked built."
    end

    attribute :build_number, :integer do
      allow_nil? false
      default 0
      public? true

      description "The version its latest build stamped: 0 before it is built, 1 at the first build, one more at each build after it."
    end

    attribute :submitted_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "When the intake was last submitted."
    end

    # When the record or a part of it last changed (`Changes.TouchParent`);
    # `updated_at` is the record's own row alone, and a save checks it.
    attribute :changed_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      writable? false
      default &DateTime.utc_now/0
      update_default &DateTime.utc_now/0
      match_other_defaults? true

      description "When the record or a part of it last changed: its history, a link, a message, a document or a task."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake_type, Alternera.Intakes.IntakeType do
      attribute_writable? true
      allow_nil? false
      public? true
    end

    belongs_to :intake_type_version, Alternera.Intakes.IntakeTypeVersion do
      attribute_writable? true
      allow_nil? false
      public? true
    end

    belongs_to :requester, Alternera.Accounts.User do
      attribute_writable? true
      allow_nil? true
      public? true
    end

    belongs_to :assignee, Alternera.Accounts.User do
      attribute_writable? true
      allow_nil? true
      public? true
    end

    belongs_to :spec, Alternera.Specs.Spec do
      attribute_writable? true
      allow_nil? true
      public? true

      description "The spec the request changes, if it names one: it starts from the spec's systems, flows and data rows, and its changes land in the spec when it is built."
    end

    has_many :events, Alternera.Intakes.IntakeEvent do
      public? true
      sort inserted_at: :asc
    end

    has_many :links, Alternera.Intakes.IntakeLink do
      public? true
      sort inserted_at: :asc
    end

    has_many :versions, Alternera.Intakes.IntakeVersion do
      public? true
    end
  end
end
