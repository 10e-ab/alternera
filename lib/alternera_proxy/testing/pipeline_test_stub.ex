defmodule AlterneraProxy.Testing.PipelineTestStub do
  @moduledoc """
  One frozen answer a pipeline test (spec 067) gives in place of the
  world outside the pipelines: the upstream's (`kind: :upstream`), or one
  call a Request step made (`kind: :call`, by the pipeline holding the
  step, the step's id and the call's `ordinal` among that step's calls).

  The request columns hold the request as it was sent (the recorded head,
  not `OriginalRequest`); the response columns the answer before any
  response step (`OriginalResponse`, the response body columns, never
  `rewritten_bodies`). Both keep a recorded exchange's and a mock's names,
  so the stub is a call `Pipelines.ApiActions.output_from_call/5` replays
  and the staleness code diffs like a mock (research R1, R8).

  A truncated body is refused: a stub that is not the whole answer would
  not be the upstream's (FR-017).
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @fields [
    :kind,
    :pipeline_id,
    :step_id,
    :ordinal,
    :method,
    :url,
    :request_headers,
    :query_params,
    :request_text_body,
    :request_binary_body,
    :request_body_file_path,
    :request_content_type,
    :request_body_size,
    :request_storage_type,
    :status_code,
    :response_headers,
    :response_text_body,
    :response_binary_body,
    :response_body_file_path,
    :response_content_type,
    :response_content_encoding,
    :response_body_size,
    :response_storage_type,
    :response_is_truncated,
    :response_time_us,
    :source_exchange_id
  ]

  postgres do
    table "pipeline_test_stubs"
    repo AlterneraProxy.Repo

    references do
      reference :pipeline_test, on_delete: :delete
      reference :tenant, on_delete: :restrict
    end

    identity_index_names unique_call: "pipeline_test_stubs_unique_call_index"
  end

  code_interface do
    domain AlterneraProxy.Testing
    define :update_answer
    define :record_staleness_state
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept @fields ++ [:pipeline_test_id]

      validate attribute_does_not_equal(:response_is_truncated, true),
        message: "the recorded answer was cut off, so it is not the whole answer"
    end

    update :update_answer do
      description "Update the saved answer (a staleness finding, a capture UPDATE)"

      accept (@fields -- [:kind, :pipeline_id, :step_id, :ordinal]) ++
               [:last_updated_from_exchange_id]

      require_atomic? false

      validate attribute_does_not_equal(:response_is_truncated, true),
        message: "the recorded answer was cut off, so it is not the whole answer"
    end

    update :edit do
      description "The pipeline test editor's change to a stub (spec 067 S12)"
      accept @fields
      require_atomic? false

      validate attribute_does_not_equal(:response_is_truncated, true),
        message: "the recorded answer was cut off, so it is not the whole answer"
    end

    update :record_staleness_state do
      description "Record a staleness check's timestamp and update-available badge (spec 067 S7)"
      accept [:last_staleness_check_at, :update_available]
      require_atomic? false
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:create) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :test_admin]}

      authorize_if {AlterneraProxy.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :test_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:upstream, :call]
    end

    attribute :pipeline_id, :uuid, public?: true
    attribute :step_id, :string, public?: true

    attribute :ordinal, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
    end

    attribute :method, :string, public?: true
    attribute :url, :string, public?: true
    attribute :request_headers, :map, public?: true
    attribute :query_params, :map, public?: true
    attribute :request_text_body, :string, public?: true
    attribute :request_binary_body, :binary, public?: true
    attribute :request_body_file_path, :string, public?: true
    attribute :request_content_type, :string, public?: true
    attribute :request_body_size, :integer, public?: true
    attribute :request_storage_type, :atom, public?: true

    attribute :status_code, :integer, public?: true
    attribute :response_headers, :map, public?: true
    attribute :response_text_body, :string, public?: true
    attribute :response_binary_body, :binary, public?: true
    attribute :response_body_file_path, :string, public?: true
    attribute :response_content_type, :string, public?: true
    attribute :response_content_encoding, :string, public?: true
    attribute :response_body_size, :integer, public?: true
    attribute :response_storage_type, :atom, public?: true

    attribute :response_is_truncated, :boolean do
      allow_nil? false
      default false
      public? true
    end

    attribute :response_time_us, :integer, public?: true
    attribute :source_exchange_id, :uuid, public?: true

    attribute :update_available, :boolean do
      allow_nil? false
      default false
      public? true
    end

    attribute :last_staleness_check_at, :utc_datetime_usec, public?: true
    attribute :last_updated_from_exchange_id, :uuid, public?: true

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :pipeline_test, AlterneraProxy.Testing.PipelineTest do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_call, [:pipeline_test_id, :kind, :pipeline_id, :step_id, :ordinal],
      nils_distinct?: false
  end
end
