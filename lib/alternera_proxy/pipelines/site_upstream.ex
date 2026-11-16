defmodule AlterneraProxy.Pipelines.SiteUpstream do
  @moduledoc """
  Whether a pipeline's requests reach a site with an upstream: the fact
  the flow's defaults and checks depend on (`Pipelines.Flow`). A new or
  seeded pipeline's flow follows where its requests come in (`site/3`):
  `[Upstream]` on the forward proxy, `[Continue]` on a reverse site with an
  upstream, empty on an answer-only one; an Upstream step is refused on an
  answer-only site
  (`Pipelines.FlowCheck`); the old shape converts by it
  (`Flow.from_legacy/2`).

  A pipeline has no site of its own: it matches hosts. Its host pattern is
  compared with the tenant's reverse-site hostnames (`HostPattern.match?/3`,
  a `*.suffix` hostname by a name below the suffix). It reaches an
  answer-only site only when at least one hostname matches and every
  matching hostname belongs to a site with no upstream. Anything else,
  no reverse site at all included, counts as an upstream: the forward
  proxy always has one.
  """

  require Logger

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Repo

  @typedoc """
  Where a pipeline's requests come in: `:forward` (no reverse-site
  hostname matches its host pattern: the forward proxy), `:reverse` (a
  matching reverse site has an upstream) or `:answer_only` (every matching
  reverse site has none).
  """
  @type site :: :forward | :reverse | :answer_only

  @doc """
  Whether pipelines of `tenant_id` with `host_pattern` reach a site with an
  upstream. True when it cannot be told (a database error is logged).
  """
  @spec for_host(String.t() | nil, String.t() | nil, module()) :: boolean()
  def for_host(tenant_id, host_pattern, repo \\ Repo),
    do: site(tenant_id, host_pattern, repo) != :answer_only

  @doc """
  Where pipelines of `tenant_id` with `host_pattern` take their requests
  from (`t:site/0`). `:forward` when there is no host pattern yet, no
  tenant, or the sites cannot be read (a database error is logged).
  """
  @spec site(String.t() | nil, String.t() | nil, module()) :: site()
  def site(tenant_id, host_pattern, repo \\ Repo)
  def site(nil, _host_pattern, _repo), do: :forward
  def site(_tenant_id, nil, _repo), do: :forward
  def site(_tenant_id, "", _repo), do: :forward
  # A hand-written import may hold anything; validation refuses it later.
  def site(_tenant_id, host_pattern, _repo) when not is_binary(host_pattern), do: :forward

  def site(tenant_id, host_pattern, repo) do
    case hostnames(tenant_id, repo) do
      {:ok, rows} -> decide_site(rows, host_pattern)
      :error -> :forward
    end
  end

  @doc """
  The decision `for_host/3` makes on rows already read: `[{hostname,
  wildcard?, upstream?}]` of one tenant. The data migration reads the rows
  once for every tenant and decides each pipeline with this.
  """
  @spec decide([{String.t(), boolean(), boolean()}], String.t() | nil) :: boolean()
  def decide(rows, host_pattern), do: decide_site(rows, host_pattern) != :answer_only

  @doc "The `t:site/0` `site/3` gives, on rows already read (see `decide/2`)."
  @spec decide_site([{String.t(), boolean(), boolean()}], String.t() | nil) :: site()
  def decide_site(_rows, host_pattern) when not is_binary(host_pattern) or host_pattern == "",
    do: :forward

  def decide_site(rows, host_pattern) do
    matched =
      Enum.filter(rows, fn {hostname, wildcard?, _up} ->
        matches?(host_pattern, hostname, wildcard?)
      end)

    cond do
      matched == [] -> :forward
      Enum.any?(matched, fn {_hostname, _wildcard?, up?} -> up? end) -> :reverse
      true -> :answer_only
    end
  end

  @doc """
  The tenant's reverse-site hostnames as `decide/2` takes them, or
  `:error` (logged).
  """
  @spec hostnames(String.t(), module()) :: {:ok, [{String.t(), boolean(), boolean()}]} | :error
  def hostnames(tenant_id, repo \\ Repo) do
    sql = """
    SELECT h.hostname, h.wildcard, s.upstream_host IS NOT NULL
      FROM reverse_site_hostnames h
      JOIN reverse_sites s ON s.id = h.reverse_site_id
     WHERE h.tenant_id = $1
    """

    case repo.query(sql, [Ecto.UUID.dump!(tenant_id)]) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [hostname, wildcard?, up?] -> {hostname, wildcard?, up?} end)}

      {:error, error} ->
        Logger.error(
          "Could not read the reverse sites of tenant #{tenant_id} to tell whether its " <>
            "pipelines have an upstream; assuming they do: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  The hostnames of reverse site `site_id` of `tenant_id` (exact, or
  `*.suffix` for a wildcard), sorted, for an API definition that names the
  site (`ApiDefinitions.hosts/2`): `{:ok, hostnames}`, `{:ok, []}` for a
  site gone, or `:error` (logged).
  """
  @spec site_hostnames(String.t(), String.t(), module()) :: {:ok, [String.t()]} | :error
  def site_hostnames(tenant_id, site_id, repo \\ Repo) do
    sql = """
    SELECT hostname FROM reverse_site_hostnames
     WHERE tenant_id = $1 AND reverse_site_id = $2
     ORDER BY hostname
    """

    case repo.query(sql, [Ecto.UUID.dump!(tenant_id), Ecto.UUID.dump!(site_id)]) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [hostname] -> hostname end)}

      {:error, error} ->
        Logger.error(
          "Could not read the hostnames of reverse site #{site_id} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        :error
    end
  end

  @doc """
  A name `hostname` stands for: itself, or for `*.suffix` a name below the
  suffix (`site-upstream-probe.<suffix>`), the probe this module tries a
  pattern against.
  """
  @spec probe_host(String.t()) :: String.t()
  def probe_host("*." <> suffix), do: "site-upstream-probe." <> suffix
  def probe_host(hostname), do: hostname

  # A `*.suffix` hostname stands for the names below the suffix: the
  # pattern is tried against one of them. A probe, not a comparison of
  # patterns: it decides `*.suffix` against a pattern for the same suffix,
  # and a pattern that matches only some names below it (a regex over the
  # first label) may be judged by the probe's name alone.
  defp matches?(pattern, "*." <> suffix, true),
    do: HostPattern.match?(pattern, "site-upstream-probe." <> suffix)

  defp matches?(pattern, hostname, _wildcard?), do: HostPattern.match?(pattern, hostname)
end
