defmodule Alternera.Pipelines.Trigger do
  @moduledoc """
  A pipeline that runs on its own: on a cron expression, at a fixed
  interval, continuously, or once per message of a plugin's message
  source (`docs/PIPELINE_SCHEDULES_DESIGN.md`).

  A run is a call of `pipeline_id`, made as `Pipelines.CallHarness` makes
  one, with `inputs` as the values of the pipeline's call inputs, inside an
  exchange on the forward side made as `as_client_id`
  (`Pipelines.Triggers.Run`). `Pipelines.Triggers` runs the triggers.

  It runs in Live (`runs_in_live`, the default environment) and in each
  of `environment_ids`, each place on its own (`Triggers.Unit`): that
  environment's served pipeline, variables, stores and settings, and a
  state of its own. The named environments need the `environments`
  licence; without it a trigger runs in Live only, if at all.

  This row holds the settings only. What changes as a trigger runs (the
  lease, the counters, the last runs) is its `Pipelines.TriggerState`, so
  that a run never writes the row a release, an export or a compare reads.

  Writing one takes `tenant_admin` or `developer`, as a pipeline does.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Pipelines.Triggers

  @writable_fields [
    :name,
    :description,
    :pipeline_id,
    :as_client_id,
    :enabled,
    :mode,
    :cron,
    :timezone,
    :interval_ms,
    :max_parallel,
    :overlap,
    :placement,
    :timeout_ms,
    :inputs,
    :record_runs,
    :idle_delay_ms,
    :backoff_base_ms,
    :backoff_max_ms,
    :notify_after_failures,
    :source,
    :source_settings,
    :retry_base_ms,
    :retry_max_ms,
    :batch_size,
    :poll_wait_ms,
    :record_source_calls,
    :runs_in_live,
    :environment_ids
  ]

  @doc """
  The kind of trigger a mode is: `:schedule` for cron, interval and
  continuous, which run by the clock, `:source` for a trigger that runs
  once for each message its source delivers. A trigger keeps its kind
  (`Triggers.Validate`).
  """
  @spec kind(atom()) :: :schedule | :source
  def kind(:source), do: :source
  def kind(_mode), do: :schedule

  @doc "The fields a create or an update may set."
  @spec writable_fields() :: [atom()]
  def writable_fields, do: @writable_fields

  postgres do
    table "pipeline_triggers"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :pipeline, on_delete: :delete
      reference :as_client, on_delete: :delete
    end
  end

  code_interface do
    domain Alternera.Pipelines
    define :list_for_tenant, action: :for_tenant, args: [:tenant_id]

    define :get_by_name,
      action: :by_name,
      args: [:tenant_id, :name],
      get?: true,
      not_found_error?: false

    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read]

    read :for_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [name: :asc])
    end

    read :by_name do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :name, :string, allow_nil?: false
      get? true
      filter expr(tenant_id == ^arg(:tenant_id) and name == ^arg(:name))
    end

    # Every enabled trigger of every tenant: what the engine runs.
    read :enabled do
      filter expr(enabled == true)
    end

    create :create do
      primary? true
      accept [:tenant_id | @writable_fields]
      validate {Alternera.Pipelines.Triggers.Validate, []}, before_action?: true
      change after_transaction(&__MODULE__.announce/3)
    end

    update :update do
      primary? true
      require_atomic? false
      accept @writable_fields
      validate {Alternera.Pipelines.Triggers.Validate, []}, before_action?: true
      change after_transaction(&__MODULE__.announce/3)
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      change after_transaction(&__MODULE__.announce/3)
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

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :developer] and
                         disabled == false
                     )
                   )
    end
  end

  changes do
    change {Alternera.Changes.TouchParent,
            parents: [{Alternera.Pipelines.Pipeline, :pipeline_id}]},
           on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # The engine reads every tenant's enabled triggers in one query.
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 64, match: ~r/^[A-Za-z0-9_.-]+$/

      description "The trigger's name, unique in the tenant: letters, digits, underscore, dot and hyphen, 1-64 characters. Export and import refer to a trigger by it, and a run's exchange is recorded under http://triggers.alternera/<name>."
    end

    attribute :description, :string do
      public? true
      constraints max_length: 1000
      description "What the trigger is for."
    end

    attribute :pipeline_id, :uuid do
      allow_nil? false
      public? true

      description "The pipeline each run calls, private or not. Its Before, own Implementation steps and After run; its pivot is skipped, so no upstream is dialed."
    end

    attribute :as_client_id, :uuid do
      allow_nil? false
      public? true

      description "The client a run's exchange is made as: whose exchange it is and whose usage it counts as. It must be active and granted to pipelines. A Request step in the pipeline names its own client."
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default false
      public? true

      description "Whether the trigger runs. A trigger an import or a release's activation creates always arrives disabled."
    end

    attribute :mode, :atom do
      allow_nil? false
      default :interval
      public? true
      constraints one_of: [:cron, :interval, :continuous, :source]

      description "cron: at the times of `cron`; interval: every `interval_ms`, start to start; continuous: the next run starts when the last one ends, `max_parallel` loops at once; consume: one run per message of `source`, `max_parallel` at once, each message settled by how its run ended."
    end

    attribute :cron, :string do
      public? true
      constraints max_length: 200

      description "cron mode: five fields (minute hour day month weekday), or six with seconds first, in `timezone`."
    end

    attribute :timezone, :string do
      allow_nil? false
      default "Etc/UTC"
      public? true
      constraints max_length: 64
      description "cron mode: the IANA time zone the cron times are in. Default Etc/UTC."
    end

    attribute :interval_ms, :integer do
      public? true
      constraints min: 1_000, max: 86_400_000

      description "interval mode: the time from one run's start to the next, in ms; 1000 to 86400000."
    end

    attribute :max_parallel, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1, max: 100

      description "The most runs in flight at once over the whole cluster; in continuous mode, the number of consumer loops; in source mode, the most messages in flight. The sum over a tenant's enabled triggers is bounded by the tenant's max_trigger_runs."
    end

    attribute :overlap, :atom do
      allow_nil? false
      default :skip
      public? true
      constraints one_of: [:skip, :coalesce, :allow]

      description "cron and interval: what a run that falls due while another of the trigger's runs is in flight does. skip: it does not happen (counted as skipped); coalesce: one run starts when the one in flight ends, however many fell due; allow: it starts while fewer than max_parallel are in flight, else it is skipped. Default skip."
    end

    attribute :placement, :atom do
      allow_nil? false
      default :one_node
      public? true
      constraints one_of: [:one_node, :spread]

      description "continuous and source mode: one_node runs every loop on one node and never two nodes at once (a lease); spread shares the loops over the nodes, relying on the queue's locks. cron and interval always run on one node. Default one_node."
    end

    attribute :timeout_ms, :integer do
      allow_nil? false
      default 60_000
      public? true
      constraints min: 1_000, max: 900_000

      description "A run's limit in ms, covering a long poll and the work: 1000 to 900000, default 60000. In source mode it is also how long a received message stays hidden from other consumers (times ceil(batch_size / max_parallel) when batch_size is set, for the wait on this node), with 30000 ms more to settle it. After a lost node the next one waits this long before its first run."
    end

    attribute :inputs, :map do
      allow_nil? false
      default %{}
      public? true

      description "Values for the pipeline's call inputs, by input name. A text value may hold templates of tenant variables and secrets, rendered at each run. In source mode the message arrives as the input `message`, which this map cannot hold."
    end

    attribute :record_runs, :boolean do
      allow_nil? false
      default true
      public? true

      description "Whether a run's exchange and the calls its steps make are recorded. Off, nothing of the run is recorded or shown live; the trigger's state still keeps its last runs. Default on."
    end

    attribute :idle_delay_ms, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0, max: 3_600_000

      description "continuous mode: the wait after an empty run (the call returned nothing), in ms. Default 0."
    end

    attribute :backoff_base_ms, :integer do
      allow_nil? false
      default 1_000
      public? true
      constraints min: 100, max: 3_600_000

      description "After a failed run the next waits this times 2 to the number of failures in a row, in ms. Default 1000."
    end

    attribute :backoff_max_ms, :integer do
      allow_nil? false
      default 300_000
      public? true
      constraints min: 100, max: 86_400_000
      description "The longest backoff wait, in ms. Default 300000."
    end

    attribute :notify_after_failures, :integer do
      allow_nil? false
      default 5
      public? true
      constraints min: 1, max: 1_000

      description "After this many failed runs in a row the tenant is notified; the next run that is done or empty resolves it. Default 5."
    end

    attribute :source, :string do
      public? true
      constraints max_length: 64

      description "source mode: the id of the plugin whose message source the trigger reads (sqs). The runner receives each message, runs the pipeline with its body as the run's POST request body and the rest as the call input `message` (id, json, attributes, receive_count, sent_at) and settles it by the run's status: 2xx deletes it, 4xx other than 401, 403, 408 and 429 rejects it, anything else retries it."
    end

    attribute :source_settings, :map do
      allow_nil? false
      default %{}
      public? true

      description "source mode: the settings of the source, as its plugin names them. A text may hold tenant variables ({{NAME}}), resolved when the source is opened; a secret ({{secret.NAME}}) only in a field the source reveals itself. ${…} is refused: a source runs outside any exchange."
    end

    attribute :retry_base_ms, :integer do
      allow_nil? false
      default 5_000
      public? true
      constraints min: 0, max: 3_600_000

      description "source mode: a retried message comes back after this times 2 to the number of earlier deliveries, in ms, unless its run answered a Retry-After. A rejected message waits this backoff alone, with base and cap of at least 1000 ms. Default 5000."
    end

    attribute :retry_max_ms, :integer do
      allow_nil? false
      default 900_000
      public? true
      constraints min: 0, max: 43_200_000

      description "source mode: the longest wait before a retried message comes back, in ms; at most the source's longest hold. Default 900000."
    end

    attribute :batch_size, :integer do
      public? true
      constraints min: 1, max: 100

      description "source mode: the most messages one poll receives, at most the source's batch (10 for SQS), kept on this node and run max_parallel at once; the next poll waits until all have started. Unset, a poll receives as many as there are free slots. A message is held for timeout_ms times ceil(batch_size / max_parallel), plus 30000 ms to settle it, which must fit the source's longest hold."
    end

    attribute :poll_wait_ms, :integer do
      public? true
      constraints min: 1_000, max: 60_000

      description "source mode: how long one poll waits for a first message, in ms, 1000 to 60000 and at most the source's own longest (20000 for Amazon SQS, Anypoint MQ and a Camel host); a save refuses a longer one. Amazon SQS counts whole seconds. Unset, the source's longest. A shorter wait answers an empty poll sooner, so an idle trigger polls more often."
    end

    attribute :record_source_calls, :atom do
      allow_nil? false
      default :off
      public? true
      constraints one_of: [:off, :messages, :all]

      description "source mode: which of the source's own calls to the broker are recorded as exchanges, made as the trigger's client in a trace whose id is the trigger's id: off (default, none), messages (every receive that brought messages and every settle call: delete, visibility change, nack) or all (every call, empty polls too: one row per long poll while idle, about 4,320 a day for a source that waits 20 s, as Amazon SQS and Anypoint MQ do). Calls count towards the client's usage plan whatever this says."
    end

    attribute :runs_in_live, :boolean do
      allow_nil? false
      default true
      public? true

      description "Whether it runs in Live, the default environment (requests in no environment). On by default."
    end

    attribute :environment_ids, {:array, :uuid} do
      allow_nil? false
      default []
      public? true

      description "The named environments it also runs in, each with that environment's pipelines, variables, stores and state (the environments licence). Empty by default."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :pipeline, Alternera.Pipelines.Pipeline do
      public? true
      define_attribute? false
    end

    belongs_to :as_client, Alternera.Accounts.Client do
      public? true
      domain Alternera.Accounts
      define_attribute? false
    end
  end

  identities do
    identity :unique_name, [:tenant_id, :name]
  end

  @doc false
  # Tells every node the tenant's triggers changed, once the write is
  # durable (`Pipelines.Triggers.changed/1`).
  def announce(_changeset, {:ok, trigger} = result, _context) do
    Triggers.changed(trigger.tenant_id)
    result
  end

  def announce(_changeset, result, _context), do: result
end
