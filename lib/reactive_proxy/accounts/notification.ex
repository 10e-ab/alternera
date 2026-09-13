defmodule ReactiveProxy.Accounts.Notification do
  @moduledoc """
  Persistent notifications stored in the database.

  Used for certificate expiry warnings and other alerts that must persist
  across page loads and only disappear when explicitly acknowledged by a user.

  Deduplication is handled via `reference_id` - e.g. `"cert_expiry:tenant_cert:<uuid>"`.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "notifications"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :acknowledged_by, on_delete: :nilify
    end
  end

  json_api do
    type "notification"

    routes do
      base "/tenants/:tenant_id/notifications"
      index :api_read
      get :read
      patch :acknowledge
    end

    default_fields [
      :id,
      :category,
      :severity,
      :title,
      :message,
      :link,
      :link_text,
      :acknowledged,
      :acknowledged_at,
      :reference_id,
      :metadata,
      :inserted_at
    ]
  end

  code_interface do
    define :create
    define :pending_for_tenant, args: [:tenant_id]
    define :acknowledge, args: [:acknowledged_by_id]
    define :resolve
    define :revive
    define :resolve_by_reference, args: [:reference_id]
    define :cleanup_old_acknowledged
  end

  actions do
    defaults [:read, :destroy]

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :category,
        :severity,
        :title,
        :message,
        :link,
        :link_text,
        :reference_id,
        :metadata
      ]

      upsert? true
      upsert_identity :unique_reference_per_tenant

      # Raising a notification asserts the condition is happening NOW, so the
      # row must not stay marked recovered. The facade routes a resolved row
      # to `:revive` instead, but that decision is made from a separate read:
      # if a concurrent `resolve` lands in between, the upsert runs against a
      # row it believed was active. Clearing `resolved_at` here makes that
      # race harmless — without it the row keeps fresh, active content while
      # every "active" filter excludes it, which is silence about a live
      # condition, the one outcome this whole feature exists to prevent.
      # `:revive` is still what clears an ACKNOWLEDGEMENT; this does not.
      change set_attribute(:resolved_at, nil)

      upsert_fields [
        :severity,
        :title,
        :message,
        :link,
        :link_text,
        :metadata,
        :resolved_at,
        :updated_at
      ]

      upsert_condition expr(acknowledged == false)
    end

    read :pending_for_tenant do
      argument :tenant_id, :uuid, allow_nil?: false

      # Recovered rows are history: they stay in the tenant's notifications
      # tab but must not keep nagging from the banner.
      filter expr(
               tenant_id == ^arg(:tenant_id) and acknowledged == false and
                 is_nil(resolved_at)
             )

      prepare fn query, _context ->
        query
        |> Ash.Query.sort(severity_rank: :desc, inserted_at: :desc)
      end
    end

    update :acknowledge do
      accept []
      require_atomic? false

      # Nullable because not every acknowledgement comes from a person: the
      # MCP tool acts as an API key, which has no user to credit. The web UI
      # always supplies one.
      argument :acknowledged_by_id, :uuid, allow_nil?: true

      change set_attribute(:acknowledged, true)
      change set_attribute(:acknowledged_at, &DateTime.utc_now/0)

      change fn changeset, _context ->
        acknowledged_by_id = Ash.Changeset.get_argument(changeset, :acknowledged_by_id)
        Ash.Changeset.change_attribute(changeset, :acknowledged_by_id, acknowledged_by_id)
      end
    end

    destroy :resolve_by_reference do
      argument :reference_id, :string, allow_nil?: false
      require_atomic? false
    end

    # Recovery, for conditions a producer watches continuously (see
    # `ReactiveProxy.Monitoring.SystemNotifications`). The row is kept as
    # history rather than destroyed: an operator who was away should still
    # be able to see that something broke and then came back.
    update :resolve do
      accept []
      require_atomic? false

      change set_attribute(:resolved_at, &DateTime.utc_now/0)
    end

    # The condition came back after having recovered. Reusing the row (the
    # reference is unique) means explicitly undoing both the resolution and
    # any earlier acknowledgement — otherwise the resurrected row would stay
    # invisible, which is exactly the silence this feature exists to prevent.
    update :revive do
      accept [:severity, :title, :message, :link, :link_text, :metadata]
      require_atomic? false

      change set_attribute(:resolved_at, nil)
      change set_attribute(:acknowledged, false)
      change set_attribute(:acknowledged_at, nil)
      change set_attribute(:acknowledged_by_id, nil)
    end

    action :cleanup_old_acknowledged, :integer do
      run fn _input, _context ->
        cutoff = DateTime.utc_now() |> DateTime.add(-30, :day)

        query =
          __MODULE__
          |> Ash.Query.filter(expr(acknowledged == true and acknowledged_at < ^cutoff))

        case Ash.bulk_destroy(query, :destroy, %{},
               actor: ReactiveProxy.SystemActor.new(),
               return_errors?: true
             ) do
          %{errors: []} = result ->
            {:ok, result.records_count || 0}

          %{errors: errors} ->
            require Logger
            Logger.error("Failed to cleanup old notifications: #{inspect(Enum.take(errors, 3))}")
            {:ok, 0}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end

    policy action_type([:update, :destroy]) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :category, :atom do
      allow_nil? false
      constraints one_of: [:certificate_expiry, :system, :security, :license]

      description "Notification category for grouping and filtering. :license marks the one installation-scoped row the seeded admin may read in Free mode."
    end

    attribute :severity, :atom do
      allow_nil? false
      constraints one_of: [:info, :warning, :error]
      description "Notification severity level"
    end

    attribute :title, :string do
      allow_nil? false
      constraints max_length: 255
    end

    attribute :message, :string do
      allow_nil? false
      constraints max_length: 1000
    end

    attribute :link, :string do
      constraints max_length: 500
      description "Optional navigation link"
    end

    attribute :link_text, :string do
      constraints max_length: 100
      description "Optional link display text"
    end

    attribute :reference_id, :string do
      allow_nil? false
      constraints max_length: 255
      description "Deduplication key, e.g. cert_expiry:tenant_cert:<uuid>"
    end

    attribute :acknowledged, :boolean do
      allow_nil? false
      default false
    end

    attribute :acknowledged_at, :utc_datetime_usec

    attribute :acknowledged_by_id, :uuid

    attribute :resolved_at, :utc_datetime_usec do
      description "Set when the underlying condition recovered. The row is " <>
                    "kept as history; a recurrence revives it."
    end

    attribute :metadata, :map do
      default %{}
      description "Optional structured metadata"
    end

    attribute :tenant_id, :uuid do
      allow_nil? true

      # Public for the same reason as ServerCertificate.tenant_id: the nested
      # JSON:API routes `/tenants/:tenant_id/notifications/:id` (get and the
      # acknowledge patch) scope the single-record lookup on this field, and
      # AshJsonApi builds that path filter with `Ash.Filter.parse_input`,
      # which refuses a private attribute — raising a bare CaseClauseError
      # from inside ash_json_api rather than a routing error. Both routes were
      # therefore dead on arrival. Not in `default_fields`, so responses are
      # unchanged.
      public? true

      description """
      The tenant this notification belongs to. nil means the notification is
      installation-scoped (e.g. an operator-facing fact about the whole
      installation, such as endpoint certificate expiry) rather than missing
      or invalid — it is intentionally surfaced only to super admins, never
      to ordinary tenant members. See the `policies` block: the
      `exists(tenant.memberships, ...)` read policy cannot match a nil
      tenant_id row (there is no tenant to traverse to), so installation-
      scoped rows are only reachable via the `system` or `SuperAdminCheck`
      bypasses.
      """
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      # nil == installation-scoped notification (see the tenant_id attribute doc).
      allow_nil? true
      attribute_writable? true
    end

    belongs_to :acknowledged_by, ReactiveProxy.Accounts.User do
      attribute_writable? true
      define_attribute? false
      source_attribute :acknowledged_by_id
    end
  end

  @severity_rank %{error: 2, warning: 1, info: 0}

  @doc """
  Worst-first ordering weight for a severity.

  Severity is an atom, and both Elixir's term order and Postgres's text order
  sort these alphabetically — `:error < :info < :warning` — so sorting the
  attribute descending puts warnings ABOVE errors, the exact opposite of
  "worst first". Rank by this instead, in Elixir; the `:severity_rank`
  calculation below is the same table for Ash-side sorts, and
  `notification_test.exs` pins the two against every value the `one_of`
  constraint allows so they cannot drift.
  """
  @spec severity_rank(atom()) :: integer()
  def severity_rank(severity), do: Map.get(@severity_rank, severity, 0)

  @doc "True while the notification is neither acknowledged nor recovered."
  @spec pending?(t()) :: boolean()
  def pending?(%__MODULE__{} = n), do: not n.acknowledged and is_nil(n.resolved_at)

  @doc """
  Sort key for a list view, descending: pending rows first, then the worst
  severity, then the newest — the order the banner uses, extended to history.
  """
  @spec display_order(t()) :: {0 | 1, non_neg_integer(), integer()}
  def display_order(%__MODULE__{} = n) do
    {if(pending?(n), do: 1, else: 0), severity_rank(n.severity),
     DateTime.to_unix(n.inserted_at, :microsecond)}
  end

  calculations do
    calculate :severity_rank,
              :integer,
              expr(
                cond do
                  severity == :error -> 2
                  severity == :warning -> 1
                  true -> 0
                end
              )
  end

  identities do
    # nils_distinct? false (NULLS NOT DISTINCT) so installation-scoped rows
    # (tenant_id: nil) still dedup on reference_id — Postgres's default
    # NULLS-DISTINCT semantics would otherwise let CertificateExpiryChecker's
    # daily upsert insert a fresh row every run for those.
    identity :unique_reference_per_tenant, [:tenant_id, :reference_id], nils_distinct?: false
  end
end
