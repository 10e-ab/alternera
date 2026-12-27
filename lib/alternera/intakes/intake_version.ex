defmodule Alternera.Intakes.IntakeVersion do
  @moduledoc """
  One entry of a request's history (a revision), or one change waiting
  for its day (a coming change).

    * A **revision** (`state: :saved`) has its `number`, counted from 1
      per request: 1 is the first submit, and each later change the next
      one, except that one person's changes within
      `Intakes.Versions.group_minutes/0` minutes fold into one
      (`Changes.RecordVersion`). `applied_at` is when it was last written.
      The numbers are internal; a person sees dates, and a version number
      only where the request was built (`Intake.build_number`).
    * A **coming change** (`state: :coming`) has a `starts_on` day and no
      number until that day; `Workers.ComingChangesWorker` writes it on
      the day (`Intakes.Versions.apply_due/1`).

  `changes` is what it changed: a key to `%{"from", "to", "by"}`, the key
  an answer's or one of `Intakes.Versions.parts/0` (`_title`,
  `_description`, `_systems`, `_flows`, `_data_rows`,
  `_scenario_changes`); `by` names who changed it. `decision_keys` are
  the changed keys
  the request type marks "changes the decision": a version with any asks
  the deciders for a fresh yes. `why` and `source` (`%{"kind" =>
  "message" | "assistant" | "submit" | "person" | "import",
  "message_id", "label"}`) say why and from where.

  Written only through `Intakes.Versions` and the request's own actions,
  as the system actor once the request's policy allowed the change; every
  member reads them.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Intakes,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Alternera.Intakes.ChangedNotifier]

  @fields [
    :intake_id,
    :number,
    :state,
    :why,
    :starts_on,
    :changes,
    :steps,
    :decision_keys,
    :source,
    :author_name,
    :saved_by_id,
    :applied_at,
    :task_made
  ]

  postgres do
    table "intake_versions"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :delete
      reference :saved_by, on_delete: :nilify
    end

    custom_indexes do
      index [:intake_id, :number]
      index [:state, :starts_on], all_tenants?: true
    end
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept @fields
    end

    create :import do
      accept @fields ++ [:inserted_at]
    end

    update :update do
      primary? true

      accept [
        :number,
        :state,
        :why,
        :starts_on,
        :changes,
        :steps,
        :decision_keys,
        :applied_at,
        :task_made
      ]

      require_atomic? false
    end

    destroy :destroy do
      primary? true
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if action_type(:read)
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_if always()
    end
  end

  # Global so `Versions.apply_due/1` (the hourly job) reads every
  # tenant's coming changes at once; the policies still keep a reader to
  # their own tenant's requests.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :number, :integer do
      allow_nil? true
      public? true
      constraints min: 1
      description "The version's number; nil while it is a coming change."
    end

    attribute :state, :atom do
      allow_nil? false
      default :saved
      public? true
      constraints one_of: [:saved, :coming]
    end

    attribute :why, :string do
      allow_nil? true
      public? true
      constraints max_length: 1000
    end

    attribute :starts_on, :date do
      allow_nil? true
      public? true
      description "The day a coming change becomes the next version."
    end

    attribute :changes, :map do
      allow_nil? false
      default %{}
      public? true
      description ~s[Key to %{"from", "to", "by"}.]
    end

    attribute :steps, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s[The saves folded into this revision, oldest first: each %{"at", "changes"}, its changes as `changes`. Empty on a revision from before steps were kept: it is one step.]
    end

    attribute :decision_keys, {:array, :string} do
      allow_nil? false
      default []
      public? true
      description "The changed keys that change the deciders' decision."
    end

    attribute :source, :map do
      allow_nil? false
      default %{}
      public? true
      description ~s[Where it came from: %{"kind", "message_id", "label"}.]
    end

    attribute :author_name, :string do
      allow_nil? true
      public? true
      constraints max_length: 200
      description "Who saved it, as shown."
    end

    attribute :applied_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "When it became the request's answers."
    end

    attribute :task_made, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether the builder's task ahead of a coming change's day was made."
    end

    attribute :inserted_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
      writable? true
    end
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake, Alternera.Intakes.Intake do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :saved_by, Alternera.Accounts.User do
      allow_nil? true
      public? true
      attribute_writable? true
    end
  end

  identities do
    identity :unique_number, [:intake_id, :number]
  end

  @doc "Whether a version or coming change changed something the deciders decided about."
  def decides?(%{decision_keys: keys}), do: keys != []
end
