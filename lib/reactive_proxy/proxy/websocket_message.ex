defmodule ReactiveProxy.Proxy.WebSocketMessage do
  @moduledoc """
  Ash resource for WebSocket message tracking.
  Records individual messages sent through WebSocket connections.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    primary_read_warning?: false,
    extensions: [AshJsonApi.Resource]

  alias ReactiveProxy.Partition.UUIDv7

  postgres do
    table "websocket_messages"
    repo ReactiveProxy.Repo

    references do
      reference :session, on_delete: :delete, on_update: :update

      # `tenant` is bound to the existing denormalized `tenant_id` column
      # (see the relationships block) purely so policies can traverse
      # `tenant.memberships`; it must not grow a live FK, matching
      # `HttpExchange` — websocket_messages is a partitioned traffic table
      # with no FK to tenants.
      reference :tenant, ignore?: true
    end
  end

  json_api do
    derive_filter? false
    derive_sort? false
    type "websocket_message"

    routes do
      base "/tenants/:tenant_id/websocket-messages"
      index :api_read
      get :api_get
    end

    default_fields [
      :id,
      :session_id,
      :direction,
      :message_type,
      :payload_size,
      :payload_preview,
      :is_masked,
      :is_compressed,
      :is_fragmented,
      :sequence_number,
      :timestamp
    ]
  end

  code_interface do
    domain ReactiveProxy.Proxy
    define :create
    define :read
    define :destroy
    define :create_text_message
    define :create_binary_message
    define :create_close_message
    define :create_ping_message
    define :create_pong_message
    define :by_session, args: [:session_id]
    define :by_direction, args: [:direction]
    define :by_message_type, args: [:message_type]
    define :recent_messages, args: [{:optional, :minutes_ago}]
    define :control_frames
    define :data_frames
  end

  actions do
    defaults [:destroy]

    read :read do
      primary? true

      pagination keyset?: true,
                 offset?: true,
                 required?: false,
                 default_limit: 100,
                 max_page_size: 250

      prepare build(sort: [id: :desc])
      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
      prepare build(sort: [id: :desc])
      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange

      # JSON:API only: masks the response for a caller who may not see the
      # tenant's recorded values unmasked. The internal :read action below
      # stays raw for the web UI, which masks for display itself.
      prepare ReactiveProxy.Proxy.Preparations.MaskApiResults
    end

    read :api_get do
      description "API get for a single WebSocket message, masked for a caller " <>
                    "who may not see the tenant's recorded values unmasked " <>
                    "(ReactiveProxy.MaskingAccess); the internal :read action stays raw"

      # See the equivalent action on HttpExchange for why this is here: the
      # real route always filters on `id` first, so this only guards a direct
      # call with no filter.
      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
      prepare ReactiveProxy.Proxy.Preparations.MaskApiResults
    end

    read :by_session do
      argument :session_id, :uuid, allow_nil?: false
      filter expr(session_id == ^arg(:session_id))
      prepare build(sort: [sequence_number: :asc])

      prepare {ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow,
               anchor_argument: :session_id}
    end

    read :by_direction do
      argument :direction, :string, allow_nil?: false
      filter expr(direction == ^arg(:direction))
      prepare build(sort: [id: :desc])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :by_message_type do
      argument :message_type, :string, allow_nil?: false
      filter expr(message_type == ^arg(:message_type))
      prepare build(sort: [id: :desc])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :recent_messages do
      argument :minutes_ago, :integer, default: 60

      prepare fn query, _context ->
        minutes = Ash.Query.get_argument(query, :minutes_ago)
        cutoff = DateTime.add(DateTime.utc_now(), -minutes, :minute)
        cutoff_id = UUIDv7.from_datetime(cutoff)
        Ash.Query.do_filter(query, id: [greater_than_or_equal: cutoff_id])
      end

      prepare build(sort: [id: :desc])
    end

    read :control_frames do
      filter expr(message_type in ["close", "ping", "pong"])
      prepare build(sort: [id: :desc])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :data_frames do
      filter expr(message_type in ["text", "binary", "continuation"])
      prepare build(sort: [id: :desc])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    create :create do
      primary? true

      accept [
        :session_id,
        :direction,
        :message_type,
        :opcode,
        :payload_size,
        :payload_preview,
        :payload_text,
        :payload_binary,
        :payload_storage_type,
        :payload_file_path,
        :is_truncated,
        :is_masked,
        :is_compressed,
        :is_fragmented,
        :sequence_number,
        :metadata,
        :timestamp
      ]

      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :timestamp) do
          nil -> Ash.Changeset.change_attribute(changeset, :timestamp, DateTime.utc_now())
          _ -> changeset
        end
      end
    end

    create :create_text_message do
      accept [
        :session_id,
        :direction,
        :payload_size,
        :payload_preview,
        :payload_text,
        :payload_storage_type,
        :payload_file_path,
        :is_truncated,
        :is_masked,
        :is_compressed,
        :is_fragmented,
        :sequence_number,
        :metadata
      ]

      change set_attribute(:message_type, "text")
      change set_attribute(:opcode, 1)

      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :timestamp) do
          nil -> Ash.Changeset.change_attribute(changeset, :timestamp, DateTime.utc_now())
          _ -> changeset
        end
      end
    end

    create :create_binary_message do
      accept [
        :session_id,
        :direction,
        :payload_size,
        :payload_preview,
        :payload_binary,
        :payload_storage_type,
        :payload_file_path,
        :is_truncated,
        :is_masked,
        :is_compressed,
        :is_fragmented,
        :sequence_number,
        :metadata
      ]

      change set_attribute(:message_type, "binary")
      change set_attribute(:opcode, 2)

      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :timestamp) do
          nil -> Ash.Changeset.change_attribute(changeset, :timestamp, DateTime.utc_now())
          _ -> changeset
        end
      end
    end

    create :create_close_message do
      accept [
        :session_id,
        :direction,
        :payload_size,
        :payload_preview,
        :payload_text,
        :payload_storage_type,
        :is_truncated,
        :is_masked,
        :sequence_number,
        :metadata
      ]

      change set_attribute(:message_type, "close")
      change set_attribute(:opcode, 8)

      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :timestamp) do
          nil -> Ash.Changeset.change_attribute(changeset, :timestamp, DateTime.utc_now())
          _ -> changeset
        end
      end
    end

    create :create_ping_message do
      accept [
        :session_id,
        :direction,
        :payload_size,
        :payload_preview,
        :payload_text,
        :payload_storage_type,
        :is_truncated,
        :is_masked,
        :sequence_number,
        :metadata
      ]

      change set_attribute(:message_type, "ping")
      change set_attribute(:opcode, 9)

      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :timestamp) do
          nil -> Ash.Changeset.change_attribute(changeset, :timestamp, DateTime.utc_now())
          _ -> changeset
        end
      end
    end

    create :create_pong_message do
      accept [
        :session_id,
        :direction,
        :payload_size,
        :payload_preview,
        :payload_text,
        :payload_storage_type,
        :is_truncated,
        :is_masked,
        :sequence_number,
        :metadata
      ]

      change set_attribute(:message_type, "pong")
      change set_attribute(:opcode, 10)

      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :timestamp) do
          nil -> Ash.Changeset.change_attribute(changeset, :timestamp, DateTime.utc_now())
          _ -> changeset
        end
      end
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can do everything
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Users with any role in the tenant can read messages
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end

    # Only system can create messages (from proxy server)
    policy action_type(:create) do
      authorize_if always()
    end

    # No membership role reaches `:admin`/`:owner` (see
    # ReactiveProxy.Proxy.HttpExchange for the same defect, found in the same
    # audit); only the super-admin bypass above ever deleted a message. No
    # user-facing destroy today (checked: no LiveView, JSON:API route or MCP
    # tool calls this action). Spelled out as an explicit refusal — see
    # HttpExchange.
    policy action_type(:destroy) do
      forbid_if always()
    end
  end

  preparations do
    # Default to ordering by timestamp descending (newest first)
    prepare build(sort: [id: :desc])

    # Partitioned traffic table: every read must be able to prune partitions.
    # See ReactiveProxy.Proxy.Errors.TimeRangeRequired.
    prepare ReactiveProxy.Proxy.Preparations.RequireTimeRange
  end

  changes do
    # Auto-populate tenant_id from session
    change fn changeset, _context ->
             case Ash.Changeset.get_attribute(changeset, :tenant_id) do
               nil ->
                 # Fetch tenant_id from the session
                 session_id = Ash.Changeset.get_attribute(changeset, :session_id)

                 if session_id do
                   case ReactiveProxy.Repo.query(
                          "SELECT tenant_id FROM websocket_sessions WHERE id = $1",
                          [Ecto.UUID.dump!(session_id)]
                        ) do
                     {:ok, %{rows: [[tenant_id_binary]]}} when not is_nil(tenant_id_binary) ->
                       {:ok, tenant_id} = Ecto.UUID.load(tenant_id_binary)
                       Ash.Changeset.change_attribute(changeset, :tenant_id, tenant_id)

                     _ ->
                       changeset
                   end
                 else
                   changeset
                 end

               _ ->
                 changeset
             end
           end,
           on: [:create]

    # Generate payload preview if payload data is provided
    change fn changeset, _context ->
             case Ash.Changeset.get_attribute(changeset, :payload_preview) do
               nil ->
                 case Ash.Changeset.get_attribute(changeset, :metadata) do
                   %{"payload" => payload} when is_binary(payload) ->
                     preview = generate_payload_preview(payload)
                     Ash.Changeset.change_attribute(changeset, :payload_preview, preview)

                   _ ->
                     changeset
                 end

               _ ->
                 changeset
             end
           end,
           on: [:create]
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  # Matches the strategy on `WebSocketSession` and `HttpExchange`.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    # Denormalized tenant_id for partitioning purposes
    # Auto-populated from session.tenant_id on create
    attribute :tenant_id, :uuid do
      allow_nil? false
      description "Tenant ID (denormalized from session for partitioning)"
      public? true
    end

    attribute :direction, :string do
      allow_nil? false
      description "Direction of the message (client_to_server or server_to_client)"
      public? true
    end

    attribute :message_type, :string do
      allow_nil? false
      description "Type of WebSocket message"
      public? true
    end

    attribute :opcode, :integer do
      allow_nil? false
      description "WebSocket opcode (0-15)"
      public? true
      constraints min: 0, max: 15
    end

    attribute :payload_size, :integer do
      default 0
      description "Size of the message payload in bytes"
      public? true
      constraints min: 0
    end

    attribute :payload_preview, :string do
      description "Preview of the message payload (truncated for large messages)"
      public? true
    end

    attribute :payload_text, :string do
      description "Full text payload (for text messages stored inline)"
      public? true
    end

    attribute :payload_binary, :binary do
      description "Full binary payload (for binary messages stored inline)"
      public? true
    end

    attribute :payload_storage_type, :string do
      description "How the payload is stored: inline_text, inline_binary, or file"
      default "inline_text"
      public? true
    end

    attribute :payload_file_path, :string do
      description "File path for large payloads stored as files"
      public? true
    end

    attribute :is_truncated, :boolean do
      description "Whether the payload was truncated due to size limits"
      default false
      public? true
    end

    attribute :is_masked, :boolean do
      default false
      description "Whether the WebSocket message was masked"
      public? true
    end

    attribute :is_compressed, :boolean do
      default false
      description "Whether the WebSocket message was compressed"
      public? true
    end

    attribute :is_fragmented, :boolean do
      default false
      description "Whether the WebSocket message was fragmented"
      public? true
    end

    attribute :timestamp, :utc_datetime_usec do
      allow_nil? false
      description "Timestamp when the message was processed"
      public? true
    end

    attribute :sequence_number, :integer do
      allow_nil? false
      description "Sequential number of the message within the session"
      public? true
      constraints min: 0
    end

    attribute :metadata, :map do
      default %{}
      description "Additional metadata about the message"
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :session, ReactiveProxy.Proxy.WebSocketSession do
      allow_nil? false
      source_attribute :session_id
      description "The WebSocket session this message belongs to"
      public? true
    end

    # Bound to the existing `tenant_id` attribute above (denormalized from
    # session for partitioning) rather than generating a new one, matching
    # `HttpExchange`. Lets the read policy probe `tenant.memberships`
    # directly instead of through `session.tenant.memberships` (partitioned,
    # RequireTimeRange-guarded `websocket_sessions`).
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      define_attribute? false
      allow_nil? false
      description "The tenant this message belongs to (denormalized from session)"
      public? true
    end
  end

  calculations do
    calculate :is_control_frame, :boolean, expr(message_type in ["close", "ping", "pong"]) do
      description "Whether this is a WebSocket control frame"
      public? true
    end

    calculate :is_data_frame,
              :boolean,
              expr(message_type in ["text", "binary", "continuation"]) do
      description "Whether this is a WebSocket data frame"
      public? true
    end

    calculate :is_large_message, :boolean, expr(payload_size > 1024) do
      description "Whether this message has a payload larger than 1KB"
      public? true
    end
  end

  # Helper function for generating payload previews
  defp generate_payload_preview(payload) when is_binary(payload) do
    if String.printable?(payload) do
      String.slice(payload, 0, 200)
    else
      "[Binary data: #{byte_size(payload)} bytes]"
    end
  end
end
