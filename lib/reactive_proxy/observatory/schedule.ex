defmodule ReactiveProxy.Observatory.Schedule do
  @moduledoc """
  A recurring test definition for the Observatory (027), evaluated every
  minute by the schedule worker.

  Unlike `Testing.Test`/`Testing.Scenario` (which validate `cron_schedule`
  only at tick time), `cron_schedule` is validated at save time with
  `Crontab.CronExpression.Parser.parse/1` (FR-024) so a malformed expression
  is caught immediately instead of silently never firing.

  Every schedule belongs to a `Observatory.Target` (`allow_nil? false`); the
  target cannot be destroyed while referenced by any schedule (see
  `Target.refuse_destroy_if_scheduled/2`).
  """

  use Ash.Resource,
    domain: ReactiveProxy.Observatory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Crontab.CronExpression.Parser

  postgres do
    table "observatory_schedules"
    repo ReactiveProxy.Repo

    references do
      reference :target, on_delete: :restrict, index?: true
    end
  end

  code_interface do
    define :create
    define :read
    define :update
    define :destroy
    define :record_run
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :name,
        :enabled,
        :cron_schedule,
        :test_type,
        :options,
        :target_id
      ]

      validate &validate_cron_schedule/2
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :name,
        :enabled,
        :cron_schedule,
        :test_type,
        :options,
        :target_id
      ]

      validate &validate_cron_schedule/2
    end

    update :record_run do
      description "Written by the scheduler worker after a schedule fires"
      primary? false
      require_atomic? false

      accept [:last_run_at, :last_run_id]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Same defense-in-depth as Target (schedules embed target references and
    # run options): system actor or super-admin only
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:is_super_admin, true)
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      description "Human label shown on runs, e.g. \"nightly staging system\""
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
    end

    attribute :cron_schedule, :string do
      allow_nil? false
    end

    attribute :test_type, :atom do
      allow_nil? false
      constraints one_of: [:system, :load, :conformance, :download]
    end

    attribute :options, :map do
      description "Run options, same shape the trigger UI produces: system -> %{mode, test_files}; load -> %{protocols, scenarios, payloads, methods, warmup, multiplier}; conformance -> %{suite}; download -> %{protocol}"
    end

    attribute :last_run_at, :utc_datetime_usec do
      description "Display metadata written by the executor; not consulted for dedup"
    end

    attribute :last_run_id, :uuid do
      description "Pointer to the most recent TestRun"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :target, ReactiveProxy.Observatory.Target do
      allow_nil? false
      attribute_writable? true
    end
  end

  defp validate_cron_schedule(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :cron_schedule) do
      nil ->
        :ok

      cron_schedule ->
        case Parser.parse(cron_schedule) do
          {:ok, _cron_expression} ->
            :ok

          {:error, reason} ->
            {:error, field: :cron_schedule, message: "invalid cron expression: #{reason}"}
        end
    end
  end
end
