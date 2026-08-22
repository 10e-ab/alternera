defmodule ReactiveProxy.Proxy.PassthroughStatsTest do
  use ExUnit.Case, async: true

  alias Ash.Resource.Info
  alias ReactiveProxy.Proxy.PassthroughStats

  describe "PassthroughStats resource" do
    test "has all required attributes" do
      attributes = PassthroughStats |> Info.attributes() |> Enum.map(& &1.name)

      required_attributes = [
        :id,
        :tenant_id,
        :period_start,
        :period_end,
        :stats_type,
        :connection_count,
        :request_count,
        :bytes_sent,
        :bytes_received,
        :total_response_time_us,
        :min_response_time_us,
        :max_response_time_us,
        :avg_response_time_us,
        :status_codes,
        :fallback_reasons,
        :host,
        :aggregation_level,
        :last_request_at,
        :last_request_host,
        :inserted_at,
        :updated_at
      ]

      for attr <- required_attributes do
        assert attr in attributes, "Missing required attribute: #{attr}"
      end
    end

    # The id is the RANGE partition key, so it MUST be a time-ordered UUIDv7:
    # a random v4 lands every row in the catch-all `*_default` partition
    # (never reclaimed by retention). The resource's `uuid_v7_primary_key`
    # default mints it app-side; callers must not supply one.
    test "id defaults to a version-7 UUID generated app-side" do
      attribute = Info.attribute(PassthroughStats, :id)
      assert is_function(attribute.default, 0)
      {:ok, <<_::48, version::4, _::76>>} = Ecto.UUID.dump(attribute.default.())
      assert version == 7
    end

    test "id is not writable and not accepted on :create" do
      refute Info.attribute(PassthroughStats, :id).writable?
      refute :id in Info.action(PassthroughStats, :create).accept
    end

    test "has correct stats_type constraints" do
      stats_type_attr =
        PassthroughStats
        |> Info.attributes()
        |> Enum.find(&(&1.name == :stats_type))

      assert stats_type_attr.constraints[:one_of] == [
               :https_passthrough,
               :https_fallback,
               :http_passthrough,
               :aggregate
             ]
    end

    test "has tenant_id as non-nullable" do
      tenant_id_attr =
        PassthroughStats
        |> Info.attributes()
        |> Enum.find(&(&1.name == :tenant_id))

      assert tenant_id_attr.allow_nil? == false
    end

    test "has unique identity on tenant_id, period_start, stats_type" do
      identities = Info.identities(PassthroughStats)
      unique_identity = Enum.find(identities, &(&1.name == :unique_period_stats))

      assert unique_identity != nil

      assert unique_identity.keys == [
               :tenant_id,
               :period_start,
               :stats_type,
               :host,
               :aggregation_level
             ]
    end

    test "has tenant multitenancy strategy" do
      assert Info.multitenancy_strategy(PassthroughStats) == :attribute
      assert Info.multitenancy_attribute(PassthroughStats) == :tenant_id
    end

    test "has correct data layer configured" do
      data_layer = Info.data_layer(PassthroughStats)
      assert data_layer == AshPostgres.DataLayer
    end

    test "has tenant relationship" do
      relationships = Info.relationships(PassthroughStats)
      tenant_relationship = Enum.find(relationships, &(&1.name == :tenant))

      assert tenant_relationship != nil
      assert tenant_relationship.destination == ReactiveProxy.Accounts.Tenant
      assert tenant_relationship.allow_nil? == false
    end

    test "has correct default values" do
      connection_count_attr =
        PassthroughStats
        |> Info.attributes()
        |> Enum.find(&(&1.name == :connection_count))

      request_count_attr =
        PassthroughStats
        |> Info.attributes()
        |> Enum.find(&(&1.name == :request_count))

      bytes_sent_attr =
        PassthroughStats
        |> Info.attributes()
        |> Enum.find(&(&1.name == :bytes_sent))

      bytes_received_attr =
        PassthroughStats
        |> Info.attributes()
        |> Enum.find(&(&1.name == :bytes_received))

      status_codes_attr =
        PassthroughStats
        |> Info.attributes()
        |> Enum.find(&(&1.name == :status_codes))

      assert connection_count_attr.default == 0
      assert request_count_attr.default == 0
      assert bytes_sent_attr.default == 0
      assert bytes_received_attr.default == 0
      assert status_codes_attr.default == %{}
    end

    test "has required actions" do
      actions = Info.actions(PassthroughStats)
      action_names = Enum.map(actions, & &1.name)

      required_actions = [:create, :read, :update, :destroy]

      for action <- required_actions do
        assert action in action_names, "Missing required action: #{action}"
      end
    end

    test "has code interface defined" do
      # Test that the resource has a code interface configured
      # The code interface is defined in the resource module
      assert function_exported?(ReactiveProxy.Proxy, :create!, 1)
      assert function_exported?(ReactiveProxy.Proxy, :read!, 1)
      assert function_exported?(ReactiveProxy.Proxy, :update!, 2)
      assert function_exported?(ReactiveProxy.Proxy, :destroy!, 1)
    end
  end
end
