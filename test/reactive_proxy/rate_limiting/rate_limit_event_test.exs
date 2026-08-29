defmodule ReactiveProxy.RateLimiting.RateLimitEventTest do
  @moduledoc """
  Covers the instance attribution on rate-limit events.

  Rate limits are counted per instance, so in a multi-instance deployment the
  row has to say which one tripped — and unlike the traffic resources it has no
  connection link to derive that from. The stamp comes from the attribute's
  default rather than the caller, which these tests pin.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.InstanceIdentity
  alias ReactiveProxy.RateLimiting.RateLimitEvent

  setup do
    {:ok, tenant} =
      Tenant.create(
        %{name: "Test Tenant for Rate Limit Events #{System.unique_integer([:positive])}"},
        authorize?: false
      )

    %{tenant: tenant}
  end

  defp create_event(attrs, tenant) do
    RateLimitEvent.create(attrs, authorize?: false, tenant: tenant.id)
  end

  describe "instance attribution" do
    test "stamps the logging instance on create", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        traffic_type: "http",
        event_type: "limit_exceeded",
        window_type: "minute",
        counter_value: 1000,
        threshold_value: 500,
        occurred_at: DateTime.utc_now()
      }

      assert {:ok, event} = create_event(attrs, tenant)
      assert event.instance_id == InstanceIdentity.id()
    end

    test "refuses a caller-supplied instance_id", %{tenant: tenant} do
      # instance_id is deliberately absent from the create action's accept
      # list: a caller must never be able to claim another instance's identity.
      # Ash rejects the unknown input outright rather than quietly dropping it,
      # so a caller that tries gets an error instead of a mis-attributed row.
      attrs = %{
        tenant_id: tenant.id,
        traffic_type: "websocket",
        event_type: "auto_resumed",
        occurred_at: DateTime.utc_now(),
        instance_id: "someone-elses-node@10.0.0.9"
      }

      assert {:error, %Ash.Error.Invalid{errors: errors}} = create_event(attrs, tenant)
      assert Enum.any?(errors, &match?(%Ash.Error.Invalid.NoSuchInput{input: :instance_id}, &1))
    end

    test "stamps the default even when the caller omits every optional field", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        traffic_type: "websocket",
        event_type: "auto_resumed",
        occurred_at: DateTime.utc_now()
      }

      assert {:ok, event} = create_event(attrs, tenant)
      assert event.instance_id == InstanceIdentity.id()
    end
  end
end
