defmodule AlterneraProxy.Proxy.PassthroughStatsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.PassthroughStats
  alias Ash.Resource.Info

  describe "PassthroughStats resource" do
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
  end
end
