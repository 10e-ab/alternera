defmodule ReactiveProxy.Observatory.TestRun do
  @moduledoc """
  Stores metadata for each test run (system tests or load tests).
  """

  require Ash.Query
  require Logger

  use Ash.Resource,
    domain: ReactiveProxy.Observatory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  @doc """
  Marks any runs stuck in :running or :pending status as :failed.
  Called on application startup to clean up after crashes/restarts.
  """
  def fail_stuck_runs do
    actor = ReactiveProxy.SystemActor.new()

    case __MODULE__
         |> Ash.Query.filter(status in [:running, :pending])
         |> Ash.read(actor: actor) do
      {:ok, stuck_runs} when stuck_runs != [] ->
        Logger.warning(
          "Observatory: marking #{length(stuck_runs)} stuck runs as failed on startup"
        )

        Enum.each(stuck_runs, fn run ->
          case fail_stuck(
                 run.id,
                 %{raw_output: "Marked as failed on server restart (was stuck in #{run.status})"},
                 actor: actor
               ) do
            {:ok, _} ->
              Logger.info(
                "Observatory: marked run #{run.id} (#{run.type}/#{run.status}) as failed"
              )

            {:error, error} ->
              Logger.error(
                "Observatory: failed to mark run #{run.id} as failed: #{inspect(error)}"
              )
          end
        end)

      {:ok, []} ->
        :ok

      {:error, error} ->
        Logger.error("Observatory: failed to query stuck runs on startup: #{inspect(error)}")
    end
  end

  @pubsub_topic "observatory:runs"

  @doc """
  Returns true if there is an active (pending or running) run of the given type.
  """
  def has_active_run?(type, actor \\ ReactiveProxy.SystemActor.new()) do
    case __MODULE__
         |> Ash.Query.filter(type == ^type and status in [:pending, :running])
         |> Ash.Query.limit(1)
         |> Ash.read(actor: actor) do
      {:ok, [_ | _]} ->
        true

      {:ok, []} ->
        false

      {:error, error} ->
        Logger.error("Observatory: failed to check active runs: #{inspect(error)}")
        # Fail-closed: assume a run is active to prevent concurrent runs on DB error
        true
    end
  end

  @doc """
  Broadcasts a run completion event via PubSub.
  """
  def broadcast_run_completed(run_id) do
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      @pubsub_topic,
      {:run_completed, run_id}
    )
  end

  postgres do
    table "observatory_test_runs"
    repo ReactiveProxy.Repo
  end

  json_api do
    type "test_run"

    routes do
      base "/observatory/test-runs"
      index :api_read
      get :read
    end
  end

  code_interface do
    define :create
    define :read
    define :start
    define :complete
    define :fail_stuck
    define :by_type, args: [:type]
    define :recent
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :type,
        :trigger,
        :protocol,
        :payload,
        :config,
        :git_sha,
        :git_branch,
        :git_commit_message
      ]
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_type do
      argument :type, :atom, allow_nil?: false, constraints: [one_of: [:system, :load]]

      filter expr(type == ^arg(:type))

      prepare fn query, _context ->
        Ash.Query.sort(query, started_at: :desc)
      end
    end

    read :recent do
      prepare fn query, _context ->
        Ash.Query.sort(query, inserted_at: :desc)
        |> Ash.Query.limit(25)
      end
    end

    update :start do
      accept []
      require_atomic? false

      change set_attribute(:status, :running)
      change set_attribute(:started_at, &DateTime.utc_now/0)
    end

    update :fail_stuck do
      accept [:raw_output]
      require_atomic? false

      change set_attribute(:status, :failed)
      change set_attribute(:finished_at, &DateTime.utc_now/0)

      change fn changeset, _context ->
        status = Ash.Changeset.get_data(changeset, :status)

        changeset =
          if Ash.Changeset.get_attribute(changeset, :raw_output) in [nil, ""] do
            Ash.Changeset.force_change_attribute(
              changeset,
              :raw_output,
              "Marked as failed (was stuck in #{status})"
            )
          else
            changeset
          end

        raw_output = Ash.Changeset.get_attribute(changeset, :raw_output)

        summary =
          cond do
            String.contains?(raw_output, "stuck in running") ->
              "Timed out (stuck in running)"

            String.contains?(raw_output, "stuck in pending") ->
              "Timed out (never started)"

            String.contains?(raw_output, "server restart") ->
              "Interrupted by server restart"

            true ->
              "Run failed: #{String.slice(raw_output, 0, 80)}"
          end

        Ash.Changeset.force_change_attribute(changeset, :failure_summary, summary)
      end
    end

    update :complete do
      accept [
        :status,
        :finished_at,
        :total_tests,
        :passed_count,
        :failed_count,
        :skipped_count,
        :raw_output,
        :failure_summary,
        :server_metrics
      ]

      require_atomic? false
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
    uuid_primary_key :id

    attribute :type, :atom do
      allow_nil? false
      constraints one_of: [:system, :load]
    end

    attribute :status, :atom do
      allow_nil? false
      default :pending
      constraints one_of: [:pending, :running, :passed, :failed, :error]
    end

    attribute :trigger, :atom do
      allow_nil? false
      default :scheduled
      constraints one_of: [:scheduled, :manual]
    end

    attribute :protocol, :string
    attribute :payload, :string
    attribute :config, :map

    attribute :git_sha, :string
    attribute :git_branch, :string
    attribute :git_commit_message, :string

    attribute :started_at, :utc_datetime_usec
    attribute :finished_at, :utc_datetime_usec

    attribute :total_tests, :integer
    attribute :passed_count, :integer
    attribute :failed_count, :integer
    attribute :skipped_count, :integer

    attribute :raw_output, :string
    attribute :failure_summary, :string

    attribute :server_metrics, :map

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end
end
