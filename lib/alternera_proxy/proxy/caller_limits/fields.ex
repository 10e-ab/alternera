defmodule AlterneraProxy.Proxy.CallerLimits.Fields do
  @moduledoc """
  The response fields that tell a caller its limits, in the shape of the
  IETF HTTPAPI draft "RateLimit header fields for HTTP": `RateLimit-Policy`
  names each limit, `RateLimit` says what is left of it.

      RateLimit-Policy: "rate";q=20;w=1, "quota";q=1000;w=86400
      RateLimit: "rate";r=19;t=1, "quota";r=999;t=41230

  For the rate, `q` is the burst and `w` the plan's period in seconds; `r`
  is how many could pass at once now, `t` the seconds until a full burst
  again. For the quota, `q` is the quota and `w` the window's length in
  seconds; `r` is what is left in the window, `t` the seconds until it
  ends. A refusal adds `Retry-After` in whole seconds, at least 1.
  """

  alias AlterneraProxy.Proxy.CallerLimits.Quota

  @doc "The fields for `plan` and what its checks found (nil for a limit it has not)."
  @spec build(map(), map() | nil, map() | nil) :: [{String.t(), String.t()}]
  def build(plan, rate_state, quota_state) do
    items =
      [rate_item(plan.rate, rate_state), quota_item(plan.quota, quota_state)]
      |> Enum.reject(&is_nil/1)

    case items do
      [] ->
        []

      items ->
        [
          {"ratelimit-policy", Enum.map_join(items, ", ", &elem(&1, 0))},
          {"ratelimit", Enum.map_join(items, ", ", &elem(&1, 1))}
        ]
    end
  end

  @doc "`Retry-After` for a wait of `retry_ms`, in whole seconds rounded up."
  @spec retry_after(non_neg_integer()) :: {String.t(), String.t()}
  def retry_after(retry_ms), do: {"retry-after", Integer.to_string(seconds(retry_ms))}

  @doc "Seconds, rounded up and at least 1, for a wait of `ms`."
  @spec seconds(non_neg_integer()) :: pos_integer()
  def seconds(ms), do: max(div(ms + 999, 1000), 1)

  defp rate_item(nil, _state), do: nil
  defp rate_item(_rate, nil), do: nil

  defp rate_item(rate, state) do
    {~s("rate";q=#{rate.burst};w=#{rate.per_seconds}),
     ~s("rate";r=#{state.remaining};t=#{div(state.reset_ms + 999, 1000)})}
  end

  defp quota_item(nil, _state), do: nil
  defp quota_item(_quota, nil), do: nil

  defp quota_item(quota, state) do
    {~s("quota";q=#{quota.requests};w=#{window_seconds(quota.period)}),
     ~s("quota";r=#{state.remaining};t=#{div(state.reset_ms + 999, 1000)})}
  end

  defp window_seconds(period) do
    {start, stop} = Quota.window(period, DateTime.utc_now())
    DateTime.diff(stop, start, :second)
  end
end
