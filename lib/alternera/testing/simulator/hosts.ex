defmodule Alternera.Testing.Simulator.Hosts do
  @moduledoc """
  The real systems a tenant's runs may call (`Testing.SimulatorHost`), as the
  dial reads them: parsed, the narrowest first, so a host's own highest rate
  holds where a wider pattern covers it too.
  """

  require Logger

  alias Alternera.HostPattern
  alias Alternera.SystemActor
  alias Alternera.Testing.SimulatorHost

  @topic "simulator:hosts"

  @type host :: %{id: String.t(), pattern: term(), max_per_second: pos_integer() | nil}

  @doc "Subscribes to `{:simulator_hosts_changed, tenant_id}`, sent on every node."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)

  @doc "Says that `tenant_id`'s allowed hosts changed."
  @spec announce(String.t()) :: :ok | {:error, term()}
  def announce(tenant_id) do
    Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, {:simulator_hosts_changed, tenant_id})
  end

  @doc "The tenant's allowed hosts; none when they could not be read, so nothing is let through."
  @spec load(String.t()) :: [host()]
  def load(tenant_id) do
    case SimulatorHost.list(actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, rows} ->
        rows
        |> Enum.flat_map(&parsed/1)
        |> Enum.sort_by(&specificity/1)

      {:error, error} ->
        Logger.error(
          "[Simulator] the allowed hosts of tenant #{tenant_id} could not be read, " <>
            "none is allowed: #{inspect(error)}"
        )

        []
    end
  end

  # An exact host, then the longest suffix.
  defp specificity(%{pattern: {:exact, _host, _port}}), do: {0, 0}
  defp specificity(%{pattern: {:suffix, suffix, _port}}), do: {1, -byte_size(suffix)}
  defp specificity(_host), do: {2, 0}

  defp parsed(row) do
    case HostPattern.parse(row.host_pattern) do
      {:ok, pattern} when pattern != :any ->
        [%{id: row.id, pattern: pattern, max_per_second: row.max_per_second}]

      other ->
        Logger.error("[Simulator] allowed host #{row.id} is left out: #{inspect(other)}")
        []
    end
  end

  @doc """
  Whether the allowed `hosts` let the calls to a rule's host `pattern`
  (`Alternera.HostPattern.parse/1`) through: `{:allowed, max_per_second}`,
  `:not_allowed`, or `:some` for a pattern that takes in more hosts than those
  allowed.
  """
  @spec reach([host()], term()) :: {:allowed, pos_integer() | nil} | :some | :not_allowed
  def reach(_hosts, :any), do: :some
  def reach(hosts, {:exact, host, _port}), do: allowed(hosts, host) || :not_allowed

  # Every host below the suffix is allowed when any one of them is by a
  # suffix of its own.
  def reach(hosts, {:suffix, suffix, _port}) do
    wide = Enum.filter(hosts, &match?({:suffix, _suffix, _port}, &1.pattern))

    cond do
      allowed = allowed(wide, "any." <> suffix) -> allowed
      Enum.any?(hosts, &below?(&1.pattern, suffix)) -> :some
      true -> :not_allowed
    end
  end

  defp below?({_tier, host, _port}, suffix) when is_binary(host),
    do: String.ends_with?(host, "." <> suffix)

  defp below?(_pattern, _suffix), do: false

  defp allowed(hosts, host) do
    with %{max_per_second: max} <- find(hosts, host), do: {:allowed, max}
  end

  @doc "The allowed host that covers `host`, or nil."
  @spec find([host()], String.t()) :: host() | nil
  def find(hosts, host) do
    host = HostPattern.normalize(host)
    Enum.find(hosts, &HostPattern.match?(&1.pattern, host))
  end
end
