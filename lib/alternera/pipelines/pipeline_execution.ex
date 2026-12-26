defmodule Alternera.Pipelines.PipelineExecution do
  @moduledoc """
  Records the execution of a pipeline against a specific request.

  One row per pipeline that ran on an exchange: each the request matched,
  and each those called, one per calling step (`Pipelines.CalledExecutions`),
  whose `summary.called_by` names the calling pipeline and step. A called
  row's steps are also nested under that step in its caller's row, and its
  caller's `reductions` and `step_time_us` include its own: what reads an
  exchange's executions as the pipelines its request went through, or adds
  up their costs, leaves called rows out (`called?/1`, the `called`
  calculation). An inline Async scope's run is one row of the holding
  pipeline, on the run's own exchange, marked by `summary.async_by` (the
  scope step's id and path and the starting exchange's id) and holding
  the scope's steps (`async_run?/1`, the `async_run` calculation); it is
  that exchange's matched row, not a called one. `summary` holds the
  pipeline-level timings and mode plus, under `steps`, each step's plugin,
  outcome, own time and reductions and the plugin's own summary;
  `reductions` is the steps' reductions in all; `success` is false and
  `error_message` set when a step failed. `step_time_us` is
  this pipeline's own steps' time; `response_time_us`, `status_code`,
  `client_ref`, `client_name`, `usage_plan_id` and `environment_id` are the
  exchange's, copied onto the row when it is written.

  The table is partitioned (list by tenant, range by UUIDv7 id) and has no
  foreign keys: rows are written by a raw `TrafficRepo` insert in
  `Pipelines.Engine`, and the references below are declared `ignore?` so
  codegen does not try to create constraints the partitioned table cannot
  carry.
  """

  use Ash.Resource,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "pipeline_executions"
    repo Alternera.Repo

    references do
      reference :pipeline, ignore?: true
      reference :tenant, ignore?: true
      reference :exchange, ignore?: true
    end
  end

  # On the resource rather than the domain: the domain lists its resources
  # at compile time, so a call to the domain from code those resources reach
  # put `Alternera.Pipelines` in a compile-time dependency cycle.
  code_interface do
    define :get_execution, action: :read, get_by: [:id]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :pipeline_id,
        :pipeline_revision,
        :tenant_id,
        :exchange_id,
        :request_id,
        :method,
        :original_url,
        :transformed_url,
        :conditions_matched,
        :summary,
        :execution_time_us,
        :reductions,
        :outside_us,
        :outside_kinds,
        :success,
        :error_message,
        :step_time_us,
        :response_time_us,
        :status_code,
        :client_ref,
        :client_name,
        :usage_plan_id,
        :environment_id
      ]
    end

    read :by_pipeline do
      argument :pipeline_id, :uuid, allow_nil?: false
      filter expr(pipeline_id == ^arg(:pipeline_id))
      prepare build(sort: [id: :desc])

      prepare Alternera.Proxy.Preparations.DefaultTrafficWindow
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [id: :desc])

      prepare Alternera.Proxy.Preparations.DefaultTrafficWindow
    end

    # The window arrives as UUIDv7 id bounds rather than a number of minutes.
    # A relative lookback and an absolute custom range are the same thing once
    # resolved, and only the caller knows which the user picked — expressing
    # it as minutes here meant a custom range lost where it sat and became a
    # lookback ending now.
    read :executions_in_window do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :from_id, :string, allow_nil?: true
      argument :to_id, :string, allow_nil?: true

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare fn query, _context ->
        query
        |> then(fn q ->
          case Ash.Query.get_argument(q, :from_id) do
            nil -> q
            from_id -> Ash.Query.do_filter(q, id: [greater_than_or_equal: from_id])
          end
        end)
        |> then(fn q ->
          case Ash.Query.get_argument(q, :to_id) do
            nil -> q
            to_id -> Ash.Query.do_filter(q, id: [less_than_or_equal: to_id])
          end
        end)
      end

      # Both bounds are optional, so a caller that names neither would ask for
      # an unbounded scan of a partitioned table. `RequireTimeRange` refuses
      # that outright; this supplies the tenant's default window instead, the
      # same one the other named reads here fall back to.
      prepare Alternera.Proxy.Preparations.DefaultTrafficWindow

      prepare build(sort: [id: :desc], limit: 500)
    end
  end

  policies do
    # System actor bypass for internal operations (proxy engine, compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Users can only access executions for pipelines in their tenants
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Pipeline executions are recorded by the system (bypass above); no user
    # writes one.
    policy action_type(:create) do
      forbid_if always()
    end
  end

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See Alternera.Proxy.Errors.TimeRangeRequired.
    prepare Alternera.Proxy.Preparations.RequireTimeRange

    # The URLs carry the request's query parameters; a user who sees the
    # tenant's values masked sees them masked here too.
    prepare Alternera.Pipelines.Preparations.MaskExecutionUrls
  end

  validations do
    # Note: present() not needed - attributes have allow_nil? false
    validate numericality(:execution_time_us, greater_than_or_equal_to: 0)
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :pipeline_id, :uuid do
      allow_nil? false
      public? true
    end

    # The pipeline's `revision` when it ran: its version of that save holds
    # the definition (`Pipelines.Revisions`). Nil on executions recorded
    # before revisions, and for a compiled version compiled before them.
    attribute :pipeline_revision, :integer do
      allow_nil? true
      public? true

      description "The revision of the pipeline that ran (its revision attribute when this execution was recorded); nil on executions recorded before revisions existed"
    end

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    # Request details
    attribute :exchange_id, :uuid do
      allow_nil? true
      public? true
      description "The HTTP exchange this pipeline execution is associated with"
    end

    attribute :request_id, :string do
      public? true
    end

    attribute :method, :string do
      public? true
    end

    attribute :original_url, :string do
      public? true
    end

    attribute :transformed_url, :string do
      public? true
    end

    # Execution details
    attribute :conditions_matched, :boolean do
      public? true
    end

    attribute :summary, :map do
      default %{}
      public? true
    end

    attribute :execution_time_us, :integer do
      public? true
    end

    # The reductions the execution's steps spent, every phase's
    # (`Pipelines.StepOutcomes.total_reductions/1`); each step's own count
    # is on its entry in `summary.steps`. Nil on a row written before steps
    # counted them.
    attribute :reductions, :integer do
      public? true
    end

    # The work the execution's steps ran outside the BEAM's schedulers, in
    # wall-clock µs, and the names of what ran it (a WebAssembly runtime, a
    # plugin host: `Plugin.Provisional.Reductions.add_outside/2`), summed as
    # `reductions` is (`Pipelines.StepOutcomes.costs/1`). The reductions do
    # not count it, so a row with these set has an incomplete count. Nil
    # when no step ran anything outside.
    attribute :outside_us, :integer do
      public? true
    end

    attribute :outside_kinds, {:array, :string} do
      public? true
    end

    # Result
    attribute :success, :boolean do
      public? true
    end

    attribute :error_message, :string do
      public? true
    end

    # This pipeline's own steps' time in µs, every phase's, called
    # pipelines' included (`Pipelines.StepOutcomes.costs/1`), unlike
    # `execution_time_us`, the cascade's engine window that every pipeline of
    # one exchange carries alike. Nil on a row written before it was kept.
    attribute :step_time_us, :integer do
      public? true
    end

    # The exchange's own outcome, copied when the row is written (the
    # exchange row is complete by then, `ExchangeBuffer.handle_post_insert/3`),
    # so Search can chart response time and split by status per pipeline
    # without joining two partitioned tables. Nil on a row written before
    # they were copied, and on an exchange that never got a response.
    attribute :response_time_us, :integer do
      public? true
    end

    attribute :status_code, :integer do
      public? true
    end

    # Who the exchange's client was and the usage plan it was counted
    # against, copied from the exchange like its outcome
    # (`Proxy.RecordedClient`), so Search can split a pipeline's executions
    # by client without the join. Nil for a client that did not sign in, and
    # on a row written before they were copied.
    attribute :client_ref, :string do
      public? true
    end

    attribute :client_name, :string do
      public? true
    end

    attribute :usage_plan_id, :uuid do
      public? true
    end

    # The environment the exchange ran in (`Proxy.RequestEnvironment`),
    # copied like the client. Nil when it ran in none.
    attribute :environment_id, :uuid do
      public? true
    end

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :pipeline, Alternera.Pipelines.Pipeline do
      attribute_writable? false
    end

    belongs_to :tenant, Alternera.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :exchange, Alternera.Proxy.HttpExchange do
      attribute_writable? false
      attribute_type :uuid
      define_attribute? false
    end
  end

  calculations do
    calculate :url_changed, :boolean, expr(original_url != transformed_url)

    calculate :has_transformations,
              :boolean,
              expr(not is_nil(summary) and map_size(summary) > 0)

    calculate :execution_date, :date, expr(fragment("?::date", inserted_at))

    # A called pipeline's row (`called?/1`), for a query to leave out.
    calculate :called, :boolean, expr(fragment("(? -> 'called_by') IS NOT NULL", summary))

    # An inline Async scope's run (`async_run?/1`), and its mark alone, for
    # a list that does not read whole summaries (`async_by/1`).
    calculate :async_run, :boolean, expr(fragment("(? -> 'async_by') IS NOT NULL", summary))
    calculate :async_by, :map, expr(fragment("(? -> 'async_by')", summary))

    # A draft's run (`draft_run?/1`), for the same lists.
    calculate :draft_run, :boolean, expr(fragment("(? -> 'draft_run') IS NOT NULL", summary))

    # A source trigger's message mark alone (`consumed/1`), for the same
    # summary-free lists.
    calculate :consumed, :map, expr(fragment("(? -> 'consumed')", summary))
  end

  @doc """
  Whether `execution` is a called pipeline's row (`summary.called_by`), not
  one the request matched. Reads a row, a record being written (atom keys)
  and one read back (string keys) alike.
  """
  @spec called?(map()) :: boolean()
  def called?(%{summary: %{} = summary}),
    do: is_map(Map.get(summary, "called_by") || Map.get(summary, :called_by))

  def called?(%{"summary" => %{} = summary}), do: called?(%{summary: summary})
  def called?(_execution), do: false

  @doc """
  Whether a draft ran, sent with **Send request** (`summary.draft_run`), and
  not a saved revision: from the loaded `draft_run` calculation, else from
  the summary.
  """
  @spec draft_run?(map()) :: boolean()
  def draft_run?(%{draft_run: draft_run?}) when is_boolean(draft_run?), do: draft_run?

  def draft_run?(%{summary: %{} = summary}),
    do: (Map.get(summary, "draft_run") || Map.get(summary, :draft_run)) == true

  def draft_run?(_execution), do: false

  @doc """
  Whether `execution` is an inline Async scope's run (`summary.async_by`),
  read as `called?/1` reads.
  """
  @spec async_run?(map()) :: boolean()
  def async_run?(execution), do: is_map(async_by(execution))

  @doc """
  The `summary.async_by` of an inline Async scope's run, else nil: from
  the loaded `async_by` calculation, else from the summary.
  """
  @spec async_by(map()) :: map() | nil
  def async_by(%{async_by: %{} = async_by}) when not is_struct(async_by), do: async_by

  def async_by(%{summary: %{} = summary}) do
    case Map.get(summary, "async_by") || Map.get(summary, :async_by) do
      %{} = async_by -> async_by
      _none -> nil
    end
  end

  def async_by(%{"summary" => %{} = summary}), do: async_by(%{summary: summary})
  def async_by(_execution), do: nil

  @doc """
  A field of an inline Async scope's run's mark (`async_by/1`), with atom
  or string keys: `:step_id` (the Async step), `:path`, `:pipeline_id` or
  `:exchange_id` (the exchange that started it). Nil for another row.
  """
  @spec async_field(map(), :step_id | :path | :pipeline_id | :exchange_id) :: term()
  def async_field(execution, key) do
    case async_by(execution) do
      nil -> nil
      async_by -> Map.get(async_by, Atom.to_string(key), Map.get(async_by, key))
    end
  end

  @doc """
  The message a source trigger's run of one message took
  (`summary.consumed`, `CallHarness.message_caller/4`), as
  `%{message_id: id, receive_count: n | nil}`, else nil: from the loaded
  `consumed` calculation, else from the summary, read as `called?/1` reads.
  """
  @spec consumed(map()) :: %{message_id: term(), receive_count: term()} | nil
  def consumed(%{consumed: %{} = consumed}) when not is_struct(consumed),
    do: consumed_mark(consumed)

  def consumed(%{summary: %{} = summary}),
    do: consumed_mark(Map.get(summary, "consumed") || Map.get(summary, :consumed))

  def consumed(%{"summary" => %{} = summary}), do: consumed(%{summary: summary})
  def consumed(_execution), do: nil

  defp consumed_mark(%{} = consumed) do
    %{
      message_id: Map.get(consumed, "message_id", Map.get(consumed, :message_id)),
      receive_count: Map.get(consumed, "receive_count", Map.get(consumed, :receive_count))
    }
  end

  defp consumed_mark(_none), do: nil

  @doc "`executions` without the called pipelines' rows (`called?/1`)."
  @spec matched([map()]) :: [map()]
  def matched(executions), do: Enum.reject(executions, &called?/1)
end
