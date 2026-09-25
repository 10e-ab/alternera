defmodule ReactiveProxy.RoutingRules.RuleExecution do
  @moduledoc """
  Records the execution of a routing rule against a specific request.

  This resource tracks when rules are applied, whether they succeed,
  and what transformations were performed.
  """

  use Ash.Resource,
    domain: ReactiveProxy.RoutingRules,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Partition.UUIDv7

  postgres do
    table "rule_executions"
    repo ReactiveProxy.Repo

    references do
      reference :routing_rule, on_delete: :delete, on_update: :update
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :routing_rule_id,
        :tenant_id,
        :exchange_id,
        :request_id,
        :method,
        :original_url,
        :transformed_url,
        :conditions_matched,
        :transformations_applied,
        :execution_time_us,
        :success,
        :error_message
      ]
    end

    read :by_rule do
      argument :routing_rule_id, :uuid, allow_nil?: false
      filter expr(routing_rule_id == ^arg(:routing_rule_id))
      prepare build(sort: [id: :desc])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [id: :desc])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :recent_executions do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :hours, :integer, default: 24

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare fn query, _context ->
        hours = Ash.Query.get_argument(query, :hours)
        cutoff = DateTime.add(DateTime.utc_now(), -hours, :hour)
        cutoff_id = UUIDv7.from_datetime(cutoff)
        Ash.Query.do_filter(query, id: [greater_than_or_equal: cutoff_id])
      end

      prepare build(sort: [id: :desc])
    end

    # The window arrives as UUIDv7 id bounds rather than a number of minutes.
    # A relative lookback and an absolute custom range are the same thing once
    # resolved, and only the caller knows which the user picked — expressing
    # it as minutes here meant a custom range lost where it sat and became a
    # lookback ending now.
    read :executions_in_window do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :from_id, :string, allow_nil?: true
      argument :to_id, :string, allow_nil?: true

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare fn query, _context ->
        query
        |> then(fn q ->
          case Ash.Query.get_argument(q, :from_id) do
            nil -> q
            from_id -> Ash.Query.do_filter(q, id: [greater_than_or_equal: from_id])
          end
        end)
        |> then(fn q ->
          case Ash.Query.get_argument(q, :to_id) do
            nil -> q
            to_id -> Ash.Query.do_filter(q, id: [less_than_or_equal: to_id])
          end
        end)
      end

      # Both bounds are optional, so a caller that names neither would ask for
      # an unbounded scan of a partitioned table. `RequireTimeRange` refuses
      # that outright; this supplies the tenant's default window instead, the
      # same one the other named reads here fall back to.
      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow

      prepare build(sort: [id: :desc], limit: 500)
    end

    read :failed_executions do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id) and success == false)
      prepare build(sort: [id: :desc])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :execution_stats do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :routing_rule_id, :uuid, allow_nil?: true

      filter expr(
               tenant_id == ^arg(:tenant_id) and
                 (is_nil(^arg(:routing_rule_id)) or routing_rule_id == ^arg(:routing_rule_id))
             )

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end
  end

  policies do
    # System actor bypass for internal operations (proxy engine, compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Tenant actors (MCP API key authentication) can access their own resources
    bypass actor_attribute_equals(:__struct__, ReactiveProxy.Accounts.Tenant) do
      authorize_if expr(tenant_id == ^actor(:id))
    end

    # Users can only access executions for rules in their tenants
    policy action_type(:read) do
      authorize_if relates_to_actor_via([:tenant, :memberships, :user])
    end

    policy action_type(:create) do
      # Rule executions are typically created by the system
      authorize_if always()
    end
  end

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See ReactiveProxy.Proxy.Errors.TimeRangeRequired.
    prepare ReactiveProxy.Proxy.Preparations.RequireTimeRange
  end

  validations do
    # Note: present() not needed - attributes have allow_nil? false
    validate numericality(:execution_time_us, greater_than_or_equal_to: 0)
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :routing_rule_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    # Request details
    attribute :exchange_id, :uuid do
      allow_nil? true
      public? true
      description "The HTTP exchange this rule execution is associated with"
    end

    attribute :request_id, :string do
      public? true
    end

    attribute :method, :string do
      public? true
    end

    attribute :original_url, :string do
      public? true
    end

    attribute :transformed_url, :string do
      public? true
    end

    # Execution details
    attribute :conditions_matched, :boolean do
      public? true
    end

    attribute :transformations_applied, :map do
      default %{}
      public? true
    end

    attribute :execution_time_us, :integer do
      public? true
    end

    # Result
    attribute :success, :boolean do
      public? true
    end

    attribute :error_message, :string do
      public? true
    end

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :routing_rule, ReactiveProxy.RoutingRules.RoutingRule do
      attribute_writable? false
    end

    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :exchange, ReactiveProxy.Proxy.HttpExchange do
      attribute_writable? false
      attribute_type :uuid
      define_attribute? false
    end
  end

  calculations do
    calculate :url_changed, :boolean, expr(original_url != transformed_url)

    calculate :has_transformations,
              :boolean,
              expr(not is_nil(transformations_applied) and map_size(transformations_applied) > 0)

    calculate :execution_date, :date, expr(fragment("?::date", inserted_at))
  end
end
