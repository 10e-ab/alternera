defmodule AlterneraProxy.Plugin.Provisional.Rate do
  @moduledoc """
  Provisional: added for Rate limit, and a change to it needs a changelog line
  but no new major (`docs/USER_PLUGINS_DESIGN.md`).

  A rate counted per key, through `AlterneraProxy.Plugin.Host`: `check/3`
  counts one request of `key` against `rate` and answers `:ok`, or
  `{:refuse, retry_in_ms}` when the key is over it. The proxy counts with the
  counter its usage plans use (generic cell rate: `burst` pass at once after a
  quiet spell, then one every `per_seconds / requests`), per node.

  The counts are the step's own: the host keeps them under the tenant and the
  step (its pipeline and id, from the context), so two steps never share
  counts and a usage plan's counts are apart from every step's. A plugin names
  only the key within them.
  """

  alias AlterneraProxy.Plugin.Host

  @typedoc "A rate: `requests` per `per_seconds`, `burst` at once."
  @type rate :: %{
          requests: pos_integer(),
          per_seconds: pos_integer(),
          burst: pos_integer()
        }

  @doc "Counts one request of `key` against `rate`, in the step's own counts."
  @spec check(map(), String.t(), rate()) :: :ok | {:refuse, pos_integer()}
  def check(context, key, %{requests: requests, per_seconds: per_seconds, burst: burst} = rate)
      when is_binary(key) and is_integer(requests) and requests > 0 and
             is_integer(per_seconds) and per_seconds > 0 and is_integer(burst) and burst > 0 do
    bucket = "step:#{Map.get(context, :pipeline_id)}/#{Map.get(context, :step)}"
    Host.impl().rate_check(Map.get(context, :tenant_id), bucket, key, rate)
  end
end
