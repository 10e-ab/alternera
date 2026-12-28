defmodule Alternera.Testing.SimulationExchange do
  @moduledoc """
  One recorded exchange of a simulation's kept copy: a request a client made
  in the recorded window, or a call that request led to, with the answer it
  got.

  A simulation keeps a copy because recordings are deleted when their
  retention is out (`Testing.Simulator.Recording` makes it). The copy holds
  what a run needs and no more: the request as the client sent it, the
  answer, when in the window it happened, and which request it belongs to
  (`root_id`; a client's request is its own root, `client` true).

  Rows are written and read in bulk through the table (`Simulator.Kept`),
  never one by one through an action; the resource is here for the table's
  definition and its deletion with the simulation. Only the system reads it:
  a row holds recorded bodies, unmasked.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "simulation_exchanges"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :simulation, on_delete: :delete
    end

    custom_indexes do
      # By simulation alone: its id is unique over all tenants.
      index [:simulation_id, :offset_us, :id],
        name: "simulation_exchanges_clients_idx",
        where: "client",
        all_tenants?: true

      index [:simulation_id, :root_id, :id],
        name: "simulation_exchanges_root_idx",
        all_tenants?: true

      index [:simulation_id, :trace_id, :offset_us, :id],
        name: "simulation_exchanges_trace_idx",
        all_tenants?: true
    end
  end

  actions do
    defaults [:read, :destroy]
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      forbid_if always()
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :exchange_id, :uuid do
      allow_nil? false
      description "The recorded exchange this is a copy of."
    end

    attribute :client, :boolean do
      allow_nil? false
      default false
      description "Whether a client made the request: a run sends it. False for a call it led to."
    end

    attribute :by_pipeline, :boolean do
      allow_nil? false
      default false

      description "Whether a pipeline's own step made the call. Such calls are made one after the other, so their order says which is which."
    end

    attribute :root_id, :uuid do
      description "The kept row of the client's request this row belongs to; its own id for that request."
    end

    attribute :trace_id, :uuid do
      allow_nil? false

      description "What ties the rows of one flow together: the recorded trace, or a value made from the correlation header."
    end

    attribute :offset_us, :integer do
      allow_nil? false
      description "When the request arrived, in microseconds from the start of the window."
    end

    attribute :position, :string do
      constraints max_length: 200

      description "Which call of its flow it is, when the recording says: the sequence header's value, or the pipeline step and pass that made it."
    end

    attribute :ordinal, :integer do
      allow_nil? false
      default 1
      description "Its place among the flow's calls to the same method, host and path, from 1."
    end

    attribute :direction, :atom do
      allow_nil? false
      constraints one_of: [:forward, :reverse]
      description "The door the request came in by."
    end

    attribute :method, :string do
      allow_nil? false
    end

    attribute :url, :string do
      allow_nil? false
      constraints trim?: false
      description "The URL as the client sent it."
    end

    attribute :host, :string do
      allow_nil? false
    end

    attribute :path, :string do
      allow_nil? false
      constraints trim?: false, allow_empty?: true
    end

    attribute :request_headers, :map do
      allow_nil? false
      default %{}
    end

    attribute :request_body, :binary do
      description "The request body, decompressed. Nil when there was none or it cannot be sent."
    end

    attribute :request_problem, :string do
      constraints max_length: 40

      description "Why the request cannot be sent as it is: cut (only its start was kept), lost, or redacted."
    end

    attribute :redacted, {:array, :string} do
      allow_nil? false
      default []
      description "The request's fields whose values were removed when it was recorded."
    end

    attribute :status_code, :integer

    attribute :response_headers, :map do
      allow_nil? false
      default %{}
    end

    attribute :response_body, :binary do
      description "The answer's body, decompressed. Nil when there was none or it cannot be returned."
    end

    attribute :response_problem, :string do
      constraints max_length: 40
      description "Why the answer cannot be returned: none (there was no answer), cut or lost."
    end

    attribute :response_time_us, :integer do
      description "How long the answer took when it was recorded."
    end
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
    end

    belongs_to :simulation, Alternera.Testing.Simulation do
      allow_nil? false
      attribute_writable? true
    end
  end
end
