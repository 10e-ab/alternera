defmodule Alternera.Pipelines.GoesLive do
  @moduledoc """
  What other parts of Alternera make live together with a pipeline, without
  `Alternera.Pipelines` depending on them: each module named in
  `config :alternera, :goes_live` implements this behaviour. Today the one
  is `Alternera.Alerts.DraftRules`, the alert rules changed in a request's
  draft.

  A release asks `check/4` before it starts, so a refusal comes with its
  reason, and runs `settle/3` inside its own transaction once what is served
  has moved: a refusal there undoes the activation
  (`Releases.activate/3`, `EnvironmentReleases.activate/4`). A rollback runs
  neither: it makes nothing new live. `committed/1` follows the commit.
  """

  @doc """
  Whether `actor` may make the pipelines of `selection` (id => revision) live
  in `environment_id` (nil for the default one). `text` says why not.
  """
  @callback check(
              tenant_id :: String.t(),
              selection :: %{String.t() => integer()},
              environment_id :: String.t() | nil,
              actor :: term()
            ) :: :ok | {:error, {:goes_live, text :: String.t()}}

  @typedoc """
  A release made live in `environment_id` (nil for the default one):
  `selection` as in `c:check/4`, `before` what the environment served until
  then.
  """
  @type release :: %{
          environment_id: String.t() | nil,
          selection: %{String.t() => integer()},
          before: %{String.t() => integer()}
        }

  @doc "Makes live what waited for the release."
  @callback settle(tenant_id :: String.t(), release(), actor :: term()) ::
              :ok | {:error, {:goes_live, text :: String.t()} | term()}

  @callback committed(tenant_id :: String.t()) :: :ok

  @doc "`c:check/4` of each module; the first refusal stops."
  @spec check(String.t(), map(), String.t() | nil, term()) :: :ok | {:error, term()}
  def check(tenant_id, selection, environment_id, actor),
    do: each(& &1.check(tenant_id, selection, environment_id, actor))

  @doc "`c:settle/3` of each module, in the caller's transaction."
  @spec settle(String.t(), release(), term()) :: :ok | {:error, term()}
  def settle(tenant_id, release, actor),
    do: each(& &1.settle(tenant_id, release, actor))

  @doc "`c:committed/1` of each module, after the commit."
  @spec committed(String.t()) :: :ok
  def committed(tenant_id), do: Enum.each(modules(), & &1.committed(tenant_id))

  defp each(fun) do
    Enum.reduce_while(modules(), :ok, fn module, :ok ->
      case fun.(module) do
        :ok -> {:cont, :ok}
        {:error, _reason} = refused -> {:halt, refused}
      end
    end)
  end

  defp modules, do: Application.get_env(:alternera, :goes_live, [])
end
