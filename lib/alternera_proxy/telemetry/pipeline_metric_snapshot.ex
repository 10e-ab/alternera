defmodule AlterneraProxy.Telemetry.PipelineMetricSnapshot do
  @moduledoc """
  One pipeline's cost for one minute on one node: how many exchanges it
  applied to, how many of its executions failed and were written, its
  steps' own time on the request and the response side, their
  reductions per exchange (`Plugin.Provisional.Reductions`), and its steps
  that ran past their timeouts (`step_timeouts`: killed by
  `Pipelines.StepWatchdog`, or stopped at the timeout by the step itself),
  and the runs its Async steps started, or did not for want of a free slot
  (`async_started`, `async_refused`, `async_skipped`), and the runs of its
  inline Async scopes that failed (`async_failed`), counted apart from
  `matched` and `failed`.
  Written by
  `Telemetry.PerformanceMetrics` at each flush, one row per pipeline that
  applied or had an execution written in the interval, beside the tenant's
  `PerformanceMetricSnapshot`. The Metrics tab's per-pipeline table reads it
  (`PerformanceMetrics.get_pipeline_metrics/2`).

  The step times are the pipeline's own: what the door spends around the
  steps of a phase (decoding a held body, encoding it) is the exchange's,
  shared by every pipeline that applied, and is in the tenant row's
  `pipeline_request_*` and `pipeline_response_*` series instead.

  A plain table, not a partition family: the rows are active pipelines times
  nodes per minute, orders of magnitude below the traffic tables. Pruned
  per tenant against `performance_metrics_retention` by `DataCleanupWorker`,
  and emptied with the tenant by `TenantDeletion`. `pipeline_id` has no
  foreign key, so a deleted pipeline keeps its history, and each row keeps
  the pipeline's name as it was when the row was written (`pipeline_name`),
  so that history still reads by name.
  """

  use Ash.Resource,
    domain: AlterneraProxy.Telemetry,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Partition.UUIDv7

  postgres do
    table "pipeline_metric_snapshots"
    repo AlterneraProxy.Repo

    custom_indexes do
      index [:tenant_id, :id]
    end
  end

  code_interface do
    domain AlterneraProxy.Telemetry
    define :create
    define :for_tenant_in_range, action: :for_tenant_in_range
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :pipeline_id,
        :pipeline_name,
        :node,
        :snapshot_at,
        :interval_seconds,
        :matched,
        :failed,
        :executions_written,
        :request_avg,
        :request_p95,
        :response_avg,
        :response_p95,
        :reductions_avg,
        :reductions_p95,
        :outside,
        :step_timeouts,
        :async_started,
        :async_refused,
        :async_skipped,
        :async_failed
      ]
    end

    read :for_tenant_in_range do
      description "A tenant's pipeline snapshots within a time range"

      argument :from_time, :utc_datetime_usec do
        allow_nil? false
      end

      # `:utc_datetime_usec` for the reason `PerformanceMetricSnapshot`
      # gives: a second-truncated upper bound hides the newest row.
      argument :to_time, :utc_datetime_usec do
        allow_nil? true
      end

      # One pipeline's rows only: the expanded row on /pipelines
      # (`PerformanceMetrics.get_pipeline_activity/3`).
      argument :pipeline_id, :uuid do
        allow_nil? true
      end

      prepare fn query, _context ->
        from_time = Ash.Query.get_argument(query, :from_time)
        to_time = Ash.Query.get_argument(query, :to_time)
        pipeline_id = Ash.Query.get_argument(query, :pipeline_id)

        query =
          Ash.Query.do_filter(query, id: [greater_than_or_equal: UUIDv7.from_datetime(from_time)])

        query =
          if pipeline_id,
            do: Ash.Query.do_filter(query, pipeline_id: pipeline_id),
            else: query

        if to_time,
          do: Ash.Query.do_filter(query, id: [less_than_or_equal: UUIDv7.upper_bound(to_time)]),
          else: query
      end

      prepare build(sort: [id: :asc])
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if always()
    end

    policy action_type(:create) do
      authorize_if always()
    end

    policy action_type(:destroy) do
      authorize_if always()
    end
  end

  # Without this, `Ash.read(..., tenant: tenant_id)` would return every
  # tenant's rows (test/alternera_proxy/multitenancy_invariant_test.exs).
  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    # Range reads filter on `id` against UUIDv7 bounds, so it must be one.
    uuid_v7_primary_key :id

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :pipeline_id, :uuid do
      allow_nil? false
      public? true
      description "The pipeline; no foreign key, so a deleted pipeline keeps its history"
    end

    attribute :pipeline_name, :string do
      allow_nil? true
      public? true

      description "The pipeline's name when the row was written; nil when it was already gone"
    end

    attribute :node, :string do
      allow_nil? false
      public? true
      constraints min_length: 1
      description "Node.self() — distinguishes rows in a multi-instance installation"
    end

    attribute :snapshot_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "Start time of this snapshot interval"
    end

    attribute :interval_seconds, :integer do
      allow_nil? false
      default 60
      public? true
      constraints min: 1
    end

    attribute :matched, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Served exchanges the pipeline applied to"
    end

    attribute :failed, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Of those, the ones whose execution failed"
    end

    attribute :executions_written, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Execution rows written for the pipeline"
    end

    attribute :request_avg, :float do
      allow_nil? false
      default 0.0
      public? true
      constraints min: 0
      description "Average of its steps' own time on the request side, µs"
    end

    attribute :request_p95, :float do
      allow_nil? false
      default 0.0
      public? true
      constraints min: 0
    end

    attribute :response_avg, :float do
      allow_nil? false
      default 0.0
      public? true
      constraints min: 0
      description "Average of its steps' own time on the response side, µs"
    end

    attribute :response_p95, :float do
      allow_nil? false
      default 0.0
      public? true
      constraints min: 0
    end

    attribute :reductions_avg, :float do
      allow_nil? false
      default 0.0
      public? true
      constraints min: 0
      description "Average of its steps' reductions per exchange, every phase's"
    end

    attribute :reductions_p95, :float do
      allow_nil? false
      default 0.0
      public? true
      constraints min: 0
    end

    attribute :step_timeouts, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description "Steps past their timeouts: step_id, plugin, phase, stopped_by, count"
    end

    attribute :async_started, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Runs its Async steps started"
    end

    attribute :async_refused, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Async steps that found no slot free and failed (async_full)"
    end

    attribute :outside, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0

      description "Exchanges whose steps of this pipeline ran work outside the BEAM, which the reductions leave out"
    end

    attribute :async_skipped, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Async steps that found no slot free and were skipped (when_full: skip)"
    end

    attribute :async_failed, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Runs of its inline Async scopes that failed, not counted in matched or failed"
    end

    timestamps()
  end
end
