defmodule ReactiveProxy.Proxy.PassthroughStatsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.PassthroughStats

  describe "PassthroughStats resource" do
    test "has all required attributes" do
      attributes = PassthroughStats |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)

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
        :total_response_time_ms,
        :min_response_time_ms,
        :max_response_time_ms,
        :avg_response_time_ms,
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

    test "has correct stats_type constraints" do
      stats_type_attr =
        PassthroughStats
        |> Ash.Resource.Info.attributes()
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
        |> Ash.Resource.Info.attributes()
        |> Enum.find(&(&1.name == :tenant_id))

      assert tenant_id_attr.allow_nil? == false
    end

    test "has unique identity on tenant_id, period_start, stats_type" do
      identities = Ash.Resource.Info.identities(PassthroughStats)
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
      assert Ash.Resource.Info.multitenancy_strategy(PassthroughStats) == :attribute
      assert Ash.Resource.Info.multitenancy_attribute(PassthroughStats) == :tenant_id
    end

    test "has correct data layer configured" do
      data_layer = Ash.Resource.Info.data_layer(PassthroughStats)
      assert data_layer == AshPostgres.DataLayer
    end

    test "has tenant relationship" do
      relationships = Ash.Resource.Info.relationships(PassthroughStats)
      tenant_relationship = Enum.find(relationships, &(&1.name == :tenant))

      assert tenant_relationship != nil
      assert tenant_relationship.destination == ReactiveProxy.Accounts.Tenant
      assert tenant_relationship.allow_nil? == false
    end

    test "has correct default values" do
      connection_count_attr =
        PassthroughStats
        |> Ash.Resource.Info.attributes()
        |> Enum.find(&(&1.name == :connection_count))

      request_count_attr =
        PassthroughStats
        |> Ash.Resource.Info.attributes()
        |> Enum.find(&(&1.name == :request_count))

      bytes_sent_attr =
        PassthroughStats
        |> Ash.Resource.Info.attributes()
        |> Enum.find(&(&1.name == :bytes_sent))

      bytes_received_attr =
        PassthroughStats
        |> Ash.Resource.Info.attributes()
        |> Enum.find(&(&1.name == :bytes_received))

      status_codes_attr =
        PassthroughStats
        |> Ash.Resource.Info.attributes()
        |> Enum.find(&(&1.name == :status_codes))

      assert connection_count_attr.default == 0
      assert request_count_attr.default == 0
      assert bytes_sent_attr.default == 0
      assert bytes_received_attr.default == 0
      assert status_codes_attr.default == %{}
    end

    test "has required actions" do
      actions = Ash.Resource.Info.actions(PassthroughStats)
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
