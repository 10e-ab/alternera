defmodule Alternera.Testing.SavedRequest do
  @moduledoc """
  A request saved in Replay (**Save request**) to send again by hand: its
  method, URL, headers and body as the form held them, and how it is sent,
  as recorded or prepared by a private pipeline (`Pipelines.PreparedRequest`)
  with the rest of the send settings.

  It is a copy: the exchange it came from (`source_exchange_id`, a plain id)
  may be cleaned away with the rest of the traffic. So it keeps whatever
  credentials the recording held for as long as it exists. The URL, headers
  and body are one encrypted value (`Alternera.Vault`, `content/1`), no
  versions are kept of it, so deleting it deletes them, and a screen masks
  them as it masks the recording.

  Deleting the pipeline leaves the request with none: it is still prepared
  by a pipeline, and is not sent until one is chosen again.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias Alternera.Accounts.Validations.EnvironmentInTenant
  alias Alternera.Testing.Validations.PipelineInTenant
  alias Alternera.Vault

  @max_body_bytes 1_048_576
  @max_head_bytes 262_144

  @typedoc """
  What is kept encrypted. A header is a row of the form: one switched off is
  kept, and not sent. `body` is decompressed.
  """
  @type content :: %{
          url: String.t(),
          headers: [%{name: String.t(), value: String.t(), enabled: boolean()}],
          body: binary() | nil
        }

  @doc "The largest body a saved request keeps, in bytes."
  @spec max_body_bytes() :: pos_integer()
  def max_body_bytes, do: @max_body_bytes

  @doc "The URL, headers and body of `saved`."
  @spec content(t()) :: {:ok, content()} | {:error, term()}
  def content(%__MODULE__{id: id, encrypted_content: encrypted}) do
    with {:ok, json} <- Vault.safe_decrypt(encrypted),
         {:ok, %{"url" => url, "headers" => headers, "body" => body}} <- Jason.decode(json),
         {:ok, headers} <- decode_headers(headers),
         {:ok, body} <- decode_body(body) do
      {:ok, %{url: url, headers: headers, body: body}}
    else
      other ->
        # What came out is not logged: it may be the content.
        reason = if match?({:error, atom} when is_atom(atom), other), do: elem(other, 1)
        Logger.error("Saved request #{id}: its content could not be read (#{inspect(reason)})")
        {:error, reason || :unreadable}
    end
  end

  # All of them or none: one left out would go unsaid on a send.
  defp decode_headers(rows) when is_list(rows) do
    headers =
      for %{"name" => name, "value" => value, "enabled" => enabled} <- rows,
          do: %{name: name, value: value, enabled: enabled}

    if length(headers) == length(rows), do: {:ok, headers}, else: {:error, :unreadable_headers}
  end

  defp decode_headers(_other), do: {:error, :unreadable_headers}

  defp decode_body(nil), do: {:ok, nil}

  defp decode_body(body) do
    case Base.decode64(body) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :unreadable_body}
    end
  end

  @doc """
  Subscribes the caller to `{:saved_requests_changed, tenant_id}`, sent when
  a request of the tenant is saved, changed or deleted.
  """
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(tenant_id), do: Phoenix.PubSub.subscribe(Alternera.PubSub, topic(tenant_id))

  @doc "Ends `subscribe/1`."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(tenant_id), do: Phoenix.PubSub.unsubscribe(Alternera.PubSub, topic(tenant_id))

  defp topic(tenant_id), do: "saved_requests:#{tenant_id}"

  @doc false
  def announce(_changeset, {:ok, saved}, _context) do
    message = {:saved_requests_changed, saved.tenant_id}

    # The row is stored either way: a missed message leaves a list to refresh.
    case Phoenix.PubSub.broadcast(Alternera.PubSub, topic(saved.tenant_id), message) do
      :ok -> :ok
      {:error, error} -> Logger.warning("Saved request not announced: #{inspect(error)}")
    end

    {:ok, saved}
  end

  def announce(_changeset, result, _context), do: result

  postgres do
    table "saved_requests"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :pipeline, on_delete: :nilify
      reference :environment, on_delete: :nilify
      reference :created_by, on_delete: :nilify
    end
  end

  code_interface do
    domain Alternera.Testing
    define :list, action: :list
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read]

    read :list do
      description "The tenant's saved requests by name, without their content."
      prepare build(sort: [name: :asc, id: :asc])
      prepare build(load: [:pipeline])

      prepare fn query, _context ->
        Ash.Query.deselect(query, [:encrypted_content])
      end
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :method,
        :mode,
        :pipeline_id,
        :client_protocol,
        :direction,
        :send_mode,
        :record_exchange,
        :reauthorize,
        :environment_id,
        :source_exchange_id
      ]

      argument :content, :map, allow_nil?: false, sensitive?: true
      change relate_actor(:created_by, allow_nil?: true, field: :id)
      change &__MODULE__.put_content/2
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :name,
        :method,
        :mode,
        :pipeline_id,
        :send_mode,
        :record_exchange,
        :reauthorize,
        :environment_id
      ]

      argument :content, :map, sensitive?: true
      change &__MODULE__.put_content/2
    end

    destroy :destroy do
      primary? true
      require_atomic? false
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}

      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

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

  changes do
    change after_transaction(&__MODULE__.announce/3), on: [:create, :update, :destroy]
  end

  # The foreign keys alone would take another tenant's.
  validations do
    validate PipelineInTenant, on: [:create, :update], where: [changing(:pipeline_id)]
    validate EnvironmentInTenant, on: [:create, :update]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
      description "What the request is listed under; unique in the tenant."
    end

    attribute :method, :string do
      allow_nil? false
      public? true
      constraints max_length: 40
      description "The request's method."
    end

    attribute :encrypted_content, :binary do
      allow_nil? false
      sensitive? true
      description "The URL, headers and body, encrypted (`content/1`)."
    end

    attribute :mode, :atom do
      allow_nil? false
      default :as_recorded
      public? true
      constraints one_of: [:as_recorded, :prepared]
      description "Whether it is sent as recorded or prepared by its pipeline."
    end

    attribute :client_protocol, :string do
      public? true
      constraints max_length: 20
      description "The protocol the client used (HTTP/1.1, HTTP/2), sent with where it can be."
    end

    attribute :direction, :atom do
      allow_nil? false
      default :forward
      public? true
      constraints one_of: [:forward, :reverse]
      description "The door it goes in by: the forward proxy or a reverse site."
    end

    attribute :send_mode, :atom do
      allow_nil? false
      default :proxy
      public? true
      constraints one_of: [:proxy, :direct]
      description "Through the proxy, or direct to the upstream."
    end

    attribute :record_exchange, :boolean do
      allow_nil? false
      default true
      public? true
      description "Whether a send is recorded as an exchange."
    end

    attribute :reauthorize, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether a send fetches a fresh token from the matching auth profile."
    end

    attribute :source_exchange_id, :uuid do
      public? true
      description "The recorded exchange it was saved from, which may be gone."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :pipeline, Alternera.Pipelines.Pipeline do
      attribute_writable? true
      public? true
    end

    belongs_to :environment, Alternera.Testing.Environment do
      attribute_writable? true
      public? true
    end

    belongs_to :created_by, Alternera.Accounts.User do
      public? true
    end
  end

  identities do
    identity :unique_name, [:tenant_id, :name] do
      field_names [:name]
      message "is already used by another saved request"
    end
  end

  @doc false
  def put_content(changeset, _context) do
    case Ash.Changeset.fetch_argument(changeset, :content) do
      {:ok, %{url: url, headers: headers, body: body}}
      when is_binary(url) and is_list(headers) and (is_binary(body) or is_nil(body)) ->
        head = Jason.encode!(%{url: url, headers: headers})

        cond do
          byte_size(body || "") > @max_body_bytes ->
            refuse(changeset, "The body is larger than 1 MiB, the most a saved request keeps.")

          byte_size(head) > @max_head_bytes ->
            refuse(changeset, "The URL and headers are larger than 256 KiB together.")

          true ->
            json =
              Jason.encode!(%{url: url, headers: headers, body: body && Base.encode64(body)})

            Ash.Changeset.force_change_attribute(
              changeset,
              :encrypted_content,
              Vault.encrypt!(json)
            )
        end

      {:ok, _other} ->
        refuse(changeset, "needs a url, headers and a body")

      :error ->
        changeset
    end
  end

  defp refuse(changeset, message),
    do: Ash.Changeset.add_error(changeset, field: :content, message: message)
end
