defmodule AlterneraProxy.Proxy.CallerLimitsUsageTest do
  @moduledoc """
  `CallerLimits.issuer_subjects/5`: an issuer's unmapped subjects ranked by
  what they used, the database total plus this node's unflushed counts,
  matched by the exact `subject:<issuer_id>:` prefix.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Proxy.CallerLimits
  alias AlterneraProxy.Proxy.CallerLimits.Quota
  alias AlterneraProxy.ReverseProxyTestHelpers, as: RP

  @plan %{quota_requests: 1000, quota_period: :day}

  setup do
    tenant = RP.create_reverse_tenant!()
    issuer = Ecto.UUID.generate()
    now = DateTime.utc_now()
    {start, _end} = Quota.window(:day, now)
    %{tenant: tenant.id, issuer: issuer, now: now, start: start}
  end

  test "adds this node's pending counts to the stored ones, and ranks by the sum", ctx do
    stored(ctx, "subject:#{ctx.issuer}:a", 5)
    stored(ctx, "subject:#{ctx.issuer}:b", 3)
    pending(ctx, "subject:#{ctx.issuer}:b", 4)
    pending(ctx, "subject:#{ctx.issuer}:c", 2)

    # Another issuer's subject and another tenant's are left out.
    stored(ctx, "subject:#{Ecto.UUID.generate()}:a", 50)
    pending(%{ctx | tenant: Ecto.UUID.generate()}, "subject:#{ctx.issuer}:a", 50)

    assert {:ok, rows} = CallerLimits.issuer_subjects(ctx.tenant, ctx.issuer, @plan, 10, ctx.now)
    assert Enum.map(rows, &{&1.subject, &1.used}) == [{"b", 7}, {"a", 5}, {"c", 2}]
  end

  defp stored(ctx, caller_key, used) do
    Repo.query!(
      """
      INSERT INTO caller_quota_usage
        (tenant_id, caller_key, bucket, period, window_start, used, updated_at)
      VALUES ($1, $2, 'site:s', 'day', $3, $4, now())
      """,
      [Ecto.UUID.dump!(ctx.tenant), caller_key, ctx.start, used]
    )
  end

  defp pending(ctx, caller_key, n) do
    row_key = {ctx.tenant, "site:s", caller_key, "day", ctx.start}
    # Pending as a flush whose write failed leaves it.
    Quota.return_pending(Quota.table(), row_key, n)
    on_exit(fn -> :ets.delete(Quota.table(), row_key) end)
  end
end
