defmodule AlterneraProxy.Resources do
  @moduledoc """
  Whether this node serves resource packages' records (spec 069): the
  licence includes `:resources` now, and the resource repo is running.

  The repo starts at boot only when the licence included the feature then
  (`AlterneraProxy.Application`, `Licensing.feature_enabled_at_boot?/1`);
  as with every licence-gated supervisor child, a licence change does not
  start or stop it. A licence that gains the feature after boot therefore
  leaves the node without a repo until it restarts, and every surface (the
  page, the routes, the MCP tools, lookups) reads `available?/0` rather
  than the licence alone, so it acts as unlicensed instead of querying a
  repo that is not there. A licence that loses the feature closes them at
  once, the repo still running.
  """

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Resources.TenantCleanup

  @doc "`:ok`, or why the records are not served: `:unlicensed`, or `:restart_needed` (licensed after boot)."
  @spec availability() :: :ok | {:error, :unlicensed | :restart_needed}
  def availability do
    cond do
      not Licensing.feature_enabled?(:resources) -> {:error, :unlicensed}
      not TenantCleanup.repo_running?() -> {:error, :restart_needed}
      true -> :ok
    end
  end

  @doc "Whether this node serves the records now (`availability/0` is `:ok`)."
  @spec available?() :: boolean()
  def available?, do: availability() == :ok
end
