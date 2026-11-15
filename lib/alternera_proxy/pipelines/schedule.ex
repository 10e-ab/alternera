defmodule AlterneraProxy.Pipelines.Schedule do
  @moduledoc """
  A pipeline that runs on its own: on a cron expression, at a fixed
  interval, continuously, or once per message of a plugin's message
  source (`docs/PIPELINE_SCHEDULES_DESIGN.md`).

  A run is a call of `pipeline_id`, made as `Pipelines.CallHarness` makes
  one, with `inputs` as the values of the pipeline's call inputs, inside an
  exchange on the forward side made as `proxy_user_id`
  (`Pipelines.Schedules.Run`). `Pipelines.Schedules` runs the schedules.

  This row holds the settings only. What changes as a schedule runs (the
  lease, the counters, the last runs) is its `Pipelines.ScheduleState`, so
  that a run never writes the row a release, an export or a compare reads.

  Writing one takes `tenant_admin`, as a pipeline does. Setting a schedule
  is free; it runs only where `pipeline_schedules` is licensed.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Pipelines.Schedules

  @writable_fields [
    :name,
    :description,
    :pipeline_id,
    :proxy_user_id,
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
    :record_source_calls
  ]

  @doc "The fields a create or an update may set."
  @spec writable_fields() :: [atom()]
  def writable_fields, do: @writable_fields

  postgres do
    table "pipeline_schedules"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :pipeline, on_delete: :delete
      reference :proxy_user, on_delete: :delete
    end
  end

  code_interface do
    domain AlterneraProxy.Pipelines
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

    # Every enabled schedule of every tenant: what the engine runs.
    read :enabled do
      filter expr(enabled == true)
    end

    create :create do
      primary? true
      accept [:tenant_id | @writable_fields]
      validate {AlterneraProxy.Pipelines.Schedules.Validate, []}, before_action?: true
      change after_transaction(&__MODULE__.announce/3)
    end

    update :update do
      primary? true
      require_atomic? false
      accept @writable_fields
      change &__MODULE__.recording_off_outside_consume/2
      validate {AlterneraProxy.Pipelines.Schedules.Validate, []}, before_action?: true
      change after_transaction(&__MODULE__.reset_on_mode_change/3)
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

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}

      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role == :tenant_admin and disabled == false
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # The engine reads every tenant's enabled schedules in one query.
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 64, match: ~r/^[A-Za-z0-9_.-]+$/

      description "The schedule's name, unique in the tenant: letters, digits, underscore, dot and hyphen, 1-64 characters. Export and import refer to a schedule by it, and a run's exchange is recorded under http://schedules.alternera/<name>."
    end

    attribute :description, :string do
      public? true
      constraints max_length: 1000
      description "What the schedule is for."
    end

    attribute :pipeline_id, :uuid do
      allow_nil? false
      public? true

      description "The pipeline each run calls, private or not. Its Before, own Implementation steps and After run; its pivot is skipped, so no upstream is dialed."
    end

    attribute :proxy_user_id, :uuid do
      allow_nil? false
      public? true

      description "The proxy user a run's exchange is made as: whose exchange it is and whose usage it counts as. It must be active and granted to pipelines. A Request step in the pipeline names its own proxy user."
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default false
      public? true

      description "Whether the schedule runs. A schedule an import or a release's activation creates always arrives disabled."
    end

    attribute :mode, :atom do
      allow_nil? false
      default :interval
      public? true
      constraints one_of: [:cron, :interval, :continuous, :consume]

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

      description "The most runs in flight at once over the whole cluster; in continuous mode, the number of consumer loops; in consume mode, the most messages in flight. The sum over a tenant's enabled schedules is bounded by the tenant's max_scheduled_runs."
    end

    attribute :overlap, :atom do
      allow_nil? false
      default :skip
      public? true
      constraints one_of: [:skip, :coalesce, :allow]

      description "cron and interval: what a run that falls due while another of the schedule's runs is in flight does. skip: it does not happen (counted as skipped); coalesce: one run starts when the one in flight ends, however many fell due; allow: it starts while fewer than max_parallel are in flight, else it is skipped. Default skip."
    end

    attribute :placement, :atom do
      allow_nil? false
      default :one_node
      public? true
      constraints one_of: [:one_node, :spread]

      description "continuous and consume mode: one_node runs every loop on one node and never two nodes at once (a lease); spread shares the loops over the nodes, relying on the queue's locks. cron and interval always run on one node. Default one_node."
    end

    attribute :timeout_ms, :integer do
      allow_nil? false
      default 60_000
      public? true
      constraints min: 1_000, max: 900_000

      description "A run's limit in ms, covering a long poll and the work: 1000 to 900000, default 60000. In consume mode it is also how long a received message stays hidden from other consumers (times ceil(batch_size / max_parallel) when batch_size is set, for the wait on this node), with 30000 ms more to settle it. After a lost node the next one waits this long before its first run."
    end

    attribute :inputs, :map do
      allow_nil? false
      default %{}
      public? true

      description "Values for the pipeline's call inputs, by input name. A text value may hold templates of tenant variables and secrets, rendered at each run. In consume mode the message arrives as the input `message`, which this map cannot hold."
    end

    attribute :record_runs, :boolean do
      allow_nil? false
      default true
      public? true

      description "Whether a run's exchange and the calls its steps make are recorded. Off, nothing of the run is recorded or shown live; the schedule's state still keeps its last runs. Default on."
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

      description "consume mode: the id of the plugin whose message source the schedule reads (sqs). The runner receives each message, runs the pipeline with its body as the run's POST request body and the rest as the call input `message` (id, json, attributes, receive_count, sent_at) and settles it by the run's status: 2xx deletes it, 4xx other than 401, 403, 408 and 429 rejects it, anything else retries it."
    end

    attribute :source_settings, :map do
      allow_nil? false
      default %{}
      public? true

      description "consume mode: the settings of the source, as its plugin names them. A text may hold tenant variables ({{NAME}}), resolved when the source is opened; a secret ({{secret.NAME}}) only in a field the source reveals itself. ${…} is refused: a source runs outside any exchange."
    end

    attribute :retry_base_ms, :integer do
      allow_nil? false
      default 5_000
      public? true
      constraints min: 0, max: 3_600_000

      description "consume mode: a retried message comes back after this times 2 to the number of earlier deliveries, in ms, unless its run answered a Retry-After. A rejected message waits this backoff alone, with base and cap of at least 1000 ms. Default 5000."
    end

    attribute :retry_max_ms, :integer do
      allow_nil? false
      default 900_000
      public? true
      constraints min: 0, max: 43_200_000

      description "consume mode: the longest wait before a retried message comes back, in ms; at most the source's longest hold. Default 900000."
    end

    attribute :batch_size, :integer do
      public? true
      constraints min: 1, max: 100

      description "consume mode: the most messages one poll receives, at most the source's batch (10 for SQS), kept on this node and run max_parallel at once; the next poll waits until all have started. Unset, a poll receives as many as there are free slots. A message is held for timeout_ms times ceil(batch_size / max_parallel), plus 30000 ms to settle it, which must fit the source's longest hold."
    end

    attribute :record_source_calls, :atom do
      allow_nil? false
      default :off
      public? true
      constraints one_of: [:off, :messages, :all]

      description "consume mode: which of the source's own calls to the broker are recorded as exchanges, made as the schedule's proxy user in a trace whose id is the schedule's id: off (default, none), messages (every receive that brought messages and every settle call: delete, visibility change, nack) or all (every call, empty polls too: one row per long poll while idle, about 4,320 a day for a source that waits 20 s, as Amazon SQS and Anypoint MQ do). Calls count towards the proxy user's usage plan whatever this says."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :pipeline, AlterneraProxy.Pipelines.Pipeline do
      public? true
      define_attribute? false
    end

    belongs_to :proxy_user, AlterneraProxy.Accounts.ProxyUser do
      public? true
      domain AlterneraProxy.Accounts
      define_attribute? false
    end
  end

  identities do
    identity :unique_name, [:tenant_id, :name]
  end

  @doc false
  # Tells every node the tenant's schedules changed, once the write is
  # durable (`Pipelines.Schedules.changed/1`).
  def announce(_changeset, {:ok, schedule} = result, _context) do
    Schedules.changed(schedule.tenant_id)
    result
  end

  def announce(_changeset, result, _context), do: result

  @doc false
  # A consumer moved to another mode stops recording its source's calls,
  # which only a consumer has: the caller need not say so (an explicit
  # `record_source_calls` is kept, and refused by `Schedules.Validate`).
  def recording_off_outside_consume(changeset, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :mode) and
         Ash.Changeset.get_attribute(changeset, :mode) != :consume and
         not names_record_source_calls?(changeset),
       do: Ash.Changeset.force_change_attribute(changeset, :record_source_calls, :off),
       else: changeset
  end

  # Whether the caller named `record_source_calls`, even as the value it
  # already has (which Ash does not count as a change).
  defp names_record_source_calls?(changeset) do
    Ash.Changeset.changing_attribute?(changeset, :record_source_calls) or
      Map.has_key?(changeset.params, :record_source_calls) or
      Map.has_key?(changeset.params, "record_source_calls")
  end

  @doc false
  # A schedule whose mode goes to or from consume starts counting afresh: a
  # loop's or a timer's runs and a consumer's messages are not the same
  # thing (`Schedules.State.reset/2`). After the commit, so a failed reset
  # (logged there) does not fail the save and its announcement reads the
  # new mode; a runner of the old mode that flushes later has its counts
  # dropped (`State.flush/6`).
  def reset_on_mode_change(changeset, {:ok, schedule} = result, _context) do
    if changeset.data.mode == :consume != (schedule.mode == :consume),
      do: Schedules.State.reset(schedule.id, schedule.tenant_id)

    result
  end

  def reset_on_mode_change(_changeset, result, _context), do: result
end
