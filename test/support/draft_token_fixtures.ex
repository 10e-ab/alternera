defmodule Alternera.DraftTokenFixtures do
  @moduledoc "Draft tokens (`Pipelines.DraftToken`) and the requests they are for, for tests."

  use Boundary, top_level?: true, check: [in: false, out: false]

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Accounts.Tenant
  alias Alternera.Editing.Document
  alias Alternera.Editing.Kinds.RequestDraft
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Pipelines.DraftToken
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers

  @doc "An open request of `tenant`, linked to `pipelines`."
  def request!(tenant, admin, pipelines \\ []) do
    key = "type_#{System.unique_integer([:positive])}"

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: key, name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, request} = Submissions.start(tenant.id, admin, type.id, "Retry a line", %{}, [])
    {:ok, request} = Submissions.get(tenant.id, admin, request.id)

    for pipeline <- pipelines,
        do: {:ok, _link} = Submissions.link(request, admin, :pipeline, pipeline.id)

    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    request
  end

  @doc """
  A saved pipeline of `tenant` for `host` whose Implementation is `steps`, with
  what `attrs` sets instead.
  """
  def pipeline!(tenant, host, steps, attrs \\ %{}) do
    %{
      tenant_id: tenant.id,
      name: "Orders #{System.unique_integer([:positive])}",
      host_pattern: host,
      priority: 50,
      implementation: steps
    }
    |> Map.merge(attrs)
    |> insert_pipeline()
  end

  @doc "A saved pipeline of `tenant` named `name`, for `host` or `:private`, whose Implementation is `steps`."
  def flow!(tenant, name, host, steps) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: name,
      host_pattern: if(host == :private, do: "*", else: host),
      private: host == :private,
      priority: 50,
      implementation: steps
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc "A Call step that runs `pipeline`."
  def call(pipeline),
    do: %{"id" => "call", "plugin" => "call", "settings" => %{"pipeline_id" => pipeline.id}}

  @doc "A Respond step that answers 200 with `body`."
  def respond(body),
    do: %{
      "id" => "answer",
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body" => body}
    }

  @doc "Takes `request`'s draft of `pipeline` and saves `changes` to it."
  def draft!(request, admin, pipeline, changes) do
    {:ok, draft} = Drafts.take(request, pipeline.id, admin)
    save_draft!(draft, admin, pipeline, changes)
  end

  @doc "Saves `pipeline` with `changes` as the content of `draft`."
  def save_draft!(draft, admin, pipeline, changes) do
    definition =
      pipeline |> Map.merge(changes) |> Document.from_stored() |> RequestDraft.definition()

    draft
    |> Ash.Changeset.for_update(:update, %{definition: definition}, actor: admin)
    |> Ash.update!(tenant: pipeline.tenant_id)
  end

  @doc "Makes a token as `actor`; `{:ok, token, record}` or `{:error, error}`."
  def make(tenant, actor, attrs) do
    result =
      DraftToken
      |> Ash.Changeset.for_create(:make, Map.merge(%{name: "Postman"}, attrs),
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.create()

    with {:ok, record} <- result, do: {:ok, record.__metadata__.plaintext_token, record}
  end

  @doc "A token of `actor` for `request`."
  def token!(tenant, actor, request, attrs \\ %{}) do
    {:ok, token, _record} = make(tenant, actor, Map.put(attrs, :intake_id, request.id))
    token
  end

  @doc "A client of `tenant` that may sign in at `site`, and an API key of its own."
  def client_with_key!(tenant, site) do
    client =
      TestHelpers.create_client(tenant, %{
        auth_methods: [:password, :api_key],
        reverse_site_ids: [site.id]
      })

    key =
      ClientApiKey
      |> Ash.Changeset.for_create(:create, %{
        client_id: client.id,
        tenant_id: tenant.id,
        name: "Draft calls"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {client, key.__metadata__.plaintext_key}
  end

  @doc "The row of `record` as stored now."
  def stored!(record),
    do: Ash.get!(DraftToken, record.id, authorize?: false, tenant: record.tenant_id)

  @doc "Turns release control on or off."
  def release_control!(tenant, on?) do
    tenant =
      Tenant
      |> Ash.get!(tenant.id, authorize?: false)
      |> Ash.Changeset.for_update(:set_release_control, %{release_control: on?},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end
end
