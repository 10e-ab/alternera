defmodule Alternera.Pipelines.ActivationGuards do
  @moduledoc """
  Checks other parts of Alternera put on making a release live, without
  `Alternera.Pipelines` depending on them: each module named in
  `config :alternera, :release_guards` has `check(tenant_id, pipeline_ids)`,
  answering `:ok` or `{:error, reason}`, and the first refusal stops the
  activation (`Releases.activate/3`, `EnvironmentReleases.activate/4`).

  Today the one guard is `Alternera.Intakes.ReleaseGate`: a release built
  against a version of a request that waits for a decider's yes is not
  made live.
  """

  @doc "`:ok`, or the first guard's refusal for the release's pipelines."
  @spec check(String.t(), [String.t()]) :: :ok | {:error, term()}
  def check(tenant_id, pipeline_ids) do
    :alternera
    |> Application.get_env(:release_guards, [])
    |> Enum.reduce_while(:ok, fn guard, :ok ->
      case guard.check(tenant_id, pipeline_ids) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
