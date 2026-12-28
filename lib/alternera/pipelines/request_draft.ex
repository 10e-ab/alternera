defmodule Alternera.Pipelines.RequestDraft do
  @moduledoc """
  A request's draft of a pipeline: a whole copy of the pipeline's
  definition kept with the request, worked on and tested while the pipeline
  itself stays as it is. Saving a draft writes this row alone. It takes no
  revision, and no traffic ever reaches it.

    * `definition`: the fields a pipeline's `:update` takes, string keys,
      as `Editing.Document.to_stored/1` gives them. `pipeline/2` lays them
      over the pipeline.
    * `base_revision`: the pipeline's revision the draft was taken from,
      `taken_at` when. How far behind the draft is follows from the
      pipeline's own `revision` (`behind/2`).
    * `saved_by_id`, `saved_by_name`, `saved_at`: the last save, none
      before the first. `save_number` counts the saves, 0 as taken, so what
      ran on a draft can say which save it ran; the older definitions are
      not kept.

  One draft per request and pipeline. It goes with either of them. The
  requests' side (who may take one, of which pipelines) is
  `Alternera.Intakes.Drafts`; editing one is the editing session of the kind
  `:request_draft` (`Editing.Kinds.RequestDraft`), whose document id is this
  row's id. Tests written for the request name the draft
  (`Testing.PipelineTest`'s `request_draft_id`).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Pipelines.Changes
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Validations.ExpectedDraftUpdatedAt
  alias Ash.Resource.Info

  require Ash.Query
  require Logger

  postgres do
    table "pipeline_request_drafts"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :delete
      reference :pipeline, on_delete: :delete
      reference :saved_by, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :pipeline_id]
    end
  end

  actions do
    defaults [:read]

    create :take do
      primary? true
      accept [:intake_id, :pipeline_id, :base_revision, :definition]
      change set_attribute(:taken_at, &DateTime.utc_now/0)
      change Alternera.Intakes.Changes.RequestOpen
      change Changes.AnnounceRequestDraft
    end

    update :update do
      primary? true
      accept [:definition]
      require_atomic? false

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The draft's updated_at as you last read it; the update is refused if it moved."
      end

      validate ExpectedDraftUpdatedAt
      change {Alternera.Editing.RecheckUpdatedAt, validation: ExpectedDraftUpdatedAt}
      change Alternera.Intakes.Changes.RequestOpen
      change Changes.ValidateRequestDraft
      change Changes.StampRequestDraft
      change Changes.AnnounceRequestDraft
    end

    # What the pipeline changed since is in the definition now
    # (`Intakes.DraftUpToDate`), so both move together.
    update :bring_up_to_date do
      accept [:definition, :base_revision]
      require_atomic? false

      change set_attribute(:taken_at, &DateTime.utc_now/0)
      change Alternera.Intakes.Changes.RequestOpen
      change Changes.ValidateRequestDraft
      change Changes.StampRequestDraft
      change Changes.AnnounceRequestDraft
    end

    # An alert rule changed in the draft (`Alerts.DraftRules`), in rows of
    # its own: nothing is written here, but the request must be open, the
    # actor one who may save the draft, and who has it open is told.
    update :rules_changed do
      accept []
      require_atomic? false
      change Alternera.Intakes.Changes.RequestOpen
      change Changes.AnnounceRequestDraft
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      change {Changes.DiscardEditingDraft, kind: :request_draft}
      change Changes.AnnounceRequestDraft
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
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Who may save a pipeline may work on a draft of one.
    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :base_revision, :integer do
      allow_nil? false
      public? true

      description "The pipeline's revision the draft was taken from, or last brought up to date with."
    end

    attribute :taken_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "When the draft was taken from that revision, or brought up to date with it."
    end

    attribute :definition, :map do
      allow_nil? false
      public? true
      description "The pipeline as the request will make it: the fields a save of it takes."
    end

    attribute :saved_by_name, :string do
      public? true
      description "Who saved the draft last, as named then; nil before the first save."
    end

    attribute :saved_at, :utc_datetime_usec, public?: true

    attribute :save_number, :integer do
      allow_nil? false
      default 0
      public? true
      description "How many times the draft was saved; 0 as it was taken."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake, Alternera.Intakes.Intake do
      allow_nil? false
      public? true
      attribute_writable? true
      domain Alternera.Intakes
    end

    belongs_to :pipeline, Pipeline do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :saved_by, Alternera.Accounts.User do
      domain Alternera.Accounts
      public? true
    end
  end

  identities do
    identity :unique_pipeline, [:intake_id, :pipeline_id] do
      message "the request already has a draft of this pipeline"
    end
  end

  @doc "The topic a tenant's request drafts are announced on (`Changes.AnnounceRequestDraft`)."
  @spec topic(String.t()) :: String.t()
  def topic(tenant_id), do: "request_drafts:#{tenant_id}"

  @doc """
  The draft as a pipeline: `pipeline` with the draft's definition in place
  of its own. The id stays the pipeline's, so its own calls, tests and store
  entries are found under it; `updated_at` is the draft's, so a write
  meant for the draft can never pass for one made on the pipeline as read
  (`Validations.ExpectedUpdatedAt`).
  """
  @spec pipeline(t(), Pipeline.t()) :: Pipeline.t()
  def pipeline(%{definition: definition, updated_at: updated_at}, %Pipeline{} = pipeline) do
    pipeline
    |> struct(attrs(definition))
    |> Map.put(:updated_at, updated_at)
  end

  @doc """
  The request's drafts as `pipelines/2` gives them, each with the number of
  the save it holds (`save_number`), which its run is recorded with.
  """
  @spec numbered(String.t(), String.t()) ::
          {:ok, [{Pipeline.t(), non_neg_integer()}]} | {:error, term()}
  def numbered(request_id, tenant_id) do
    with {:ok, drafts} <- read(request_id, tenant_id) do
      {:ok,
       for(
         %{pipeline: %Pipeline{} = live} = draft <- drafts,
         do: {pipeline(draft, live), draft.save_number}
       )}
    end
  end

  @doc "The pipelines request `request_id` holds drafts of, each as its draft, read as the system."
  @spec pipelines(String.t(), String.t()) :: {:ok, [Pipeline.t()]} | {:error, term()}
  def pipelines(request_id, tenant_id) do
    with {:ok, drafts} <- numbered(request_id, tenant_id),
         do: {:ok, Enum.map(drafts, &elem(&1, 0))}
  end

  defp read(request_id, tenant_id) do
    __MODULE__
    |> Ash.Query.filter(intake_id == ^request_id)
    |> Ash.Query.load(:pipeline)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, [_ | _] = drafts} ->
        {:ok, drafts}

      {:ok, []} ->
        Logger.warning("Request #{request_id} holds no draft: nothing to run")
        {:error, :no_draft}

      {:error, error} ->
        Logger.error("The drafts of request #{request_id} were not read: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "A definition with the atom keys an action or `struct/2` takes; other keys are left out."
  @spec attrs(map()) :: map()
  def attrs(definition) do
    for field <- fields(), {:ok, value} <- [fetch(definition, field)], into: %{} do
      {field, value}
    end
  end

  defp fetch(definition, field) do
    with :error <- Map.fetch(definition, Atom.to_string(field)), do: Map.fetch(definition, field)
  end

  defp fields, do: Info.action(Pipeline, :update).accept

  @doc "How many revisions `pipeline` has taken since the draft was taken."
  @spec behind(t(), %{revision: integer()}) :: non_neg_integer()
  def behind(%{base_revision: base}, %{revision: revision}), do: max(revision - base, 0)
end
