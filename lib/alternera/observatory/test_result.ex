defmodule Alternera.Observatory.TestResult do
  @moduledoc """
  Stores individual test outcomes per test run.
  """

  use Ash.Resource,
    domain: Alternera.Observatory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "observatory_test_results"
    repo Alternera.Repo

    custom_indexes do
      index [:test_run_id]
      index [:test_run_id, :status]
    end
  end

  json_api do
    type "test_result"

    routes do
      base "/observatory/test-results"
      index :api_read
      get :read
    end
  end

  code_interface do
    define :create
    define :failures_by_run, args: [:test_run_id]
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :test_file,
        :test_name,
        :status,
        :duration_us,
        :error_message,
        :stacktrace,
        :test_run_id
      ]
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :failures_by_run do
      argument :test_run_id, :uuid, allow_nil?: false

      filter expr(test_run_id == ^arg(:test_run_id) and status in [:fail, :error])

      prepare fn query, _context ->
        Ash.Query.sort(query, [:test_file])
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Runs hold the runner's raw output and the target's hosts and ports,
    # installation-wide: as `Target`, a super admin is the only person who
    # reads them directly. The Observatory's pages read as the system, behind
    # `Features.observatory_enabled?/0`; this holds the JSON:API to it.
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:is_super_admin, true)
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :test_file, :string do
      allow_nil? false
    end

    attribute :test_name, :string

    attribute :status, :atom do
      allow_nil? false
      constraints one_of: [:pass, :fail, :skip, :error]
    end

    attribute :duration_us, :integer
    attribute :error_message, :string
    attribute :stacktrace, :string

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :test_run, Alternera.Observatory.TestRun do
      allow_nil? false
      public? true
    end
  end
end
