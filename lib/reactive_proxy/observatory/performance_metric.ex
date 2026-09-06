defmodule ReactiveProxy.Observatory.PerformanceMetric do
  @moduledoc """
  Stores load test performance metrics per test run.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Observatory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "observatory_performance_metrics"
    repo ReactiveProxy.Repo

    custom_indexes do
      index [:test_run_id]
      index [:metric_name, :scenario_number]
    end
  end

  json_api do
    type "performance_metric"

    routes do
      base "/observatory/performance-metrics"
      index :api_read
      get :read
    end
  end

  code_interface do
    define :create
    define :by_run, args: [:test_run_id]
    define :trend, args: [:metric_name, :scenario_number]
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :scenario_name,
        :scenario_number,
        :metric_name,
        :value,
        :unit,
        :test_run_id
      ]
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_run do
      argument :test_run_id, :uuid, allow_nil?: false

      filter expr(test_run_id == ^arg(:test_run_id))

      prepare fn query, _context ->
        Ash.Query.sort(query, [:scenario_number, :metric_name])
      end
    end

    read :trend do
      argument :metric_name, :string, allow_nil?: false
      argument :scenario_number, :integer, allow_nil?: false

      filter expr(metric_name == ^arg(:metric_name) and scenario_number == ^arg(:scenario_number))

      prepare fn query, _context ->
        query
        |> Ash.Query.load(:test_run)
        |> Ash.Query.sort(inserted_at: :asc)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if always()
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :scenario_name, :string do
      allow_nil? false
    end

    attribute :scenario_number, :integer do
      allow_nil? false
    end

    attribute :metric_name, :string do
      allow_nil? false
    end

    attribute :value, :float do
      allow_nil? false
    end

    attribute :unit, :string do
      allow_nil? false
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :test_run, ReactiveProxy.Observatory.TestRun do
      allow_nil? false
      public? true
    end
  end
end
