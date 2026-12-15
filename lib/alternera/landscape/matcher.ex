defmodule Alternera.Landscape.Matcher do
  @moduledoc """
  Which system a host belongs to (spec 070, FR-007): the system whose
  endpoint matches it most specifically.

  Specificity, most specific first:

    1. the tier: an exact host before a `*.suffix`;
    2. within the suffix tier, the longer suffix (`*.billing.example.com`
       before `*.example.com`);
    3. an endpoint with a port before one without, for a request on that
       port (an endpoint with a port never matches another port, nor a
       connection whose port is unknown);
    4. asked for one environment, an endpoint of that environment before
       one for every environment; asked for none (recorded traffic, which
       carries no environment), an endpoint for every environment before
       one of a single environment;
    5. the endpoint created first.

  Endpoints are exact or suffix only (`Changes.EndpointPattern`), and two
  of different systems with the same text cannot overlap in environment, so
  steps 1 to 3 decide between systems. Steps 4 and 5 decide only between
  endpoints of different single environments, which recorded traffic
  cannot tell apart (the same host named for Staging in one system and for
  Production in another).

  The candidates come from `HostPattern.Index`, which finds the exact and
  suffix entries by map lookups, so the cost per host does not grow with
  the number of endpoints.
  """

  alias Alternera.HostPattern
  alias Alternera.HostPattern.Index

  @enforce_keys [:index, :entries]
  defstruct [:index, :entries]

  @type entry :: %{
          endpoint_id: String.t() | nil,
          system_id: String.t(),
          environment_id: String.t() | nil,
          parsed: HostPattern.parsed(),
          inserted_at: DateTime.t() | nil
        }

  @type t :: %__MODULE__{index: Index.t(), entries: [entry()]}

  @doc """
  Parses an endpoint's host pattern: `{:ok, parsed}` for an exact or suffix
  pattern, `{:error, message}` for anything else, the message as a user
  reads it.
  """
  @spec parse_endpoint(String.t() | nil) :: {:ok, HostPattern.parsed()} | {:error, String.t()}
  def parse_endpoint(text) when is_binary(text) do
    case HostPattern.parse(text) do
      {:ok, {tier, _value, _port} = parsed} when tier in [:exact, :suffix] ->
        {:ok, parsed}

      {:ok, :any} ->
        {:error, every_host_message()}

      {:ok, {:pattern, regex, _port}} ->
        if Regex.source(regex) == "^.*$",
          do: {:error, every_host_message()},
          else:
            {:error,
             "globs and regular expressions are not taken for an endpoint: write an exact " <>
               "host (api.example.com) or *. and a domain (*.example.com), with an optional :port"}

      {:error, _reason} ->
        {:error, "#{String.trim(text)} is not a host, nor *. and a domain"}
    end
  end

  def parse_endpoint(_text), do: {:error, "an endpoint needs a host"}

  defp every_host_message,
    do: "an endpoint that matches every host is not allowed: name the system's hosts"

  @doc """
  Builds a matcher over endpoints, each a map or struct with
  `:host_pattern`, `:external_system_id` and optionally `:id`,
  `:environment_id` and `:inserted_at`. An endpoint whose pattern is not
  exact or suffix (none should be stored) is left out.
  """
  @spec build([map()]) :: t()
  def build(endpoints) when is_list(endpoints) do
    entries =
      for endpoint <- endpoints,
          {:ok, parsed} <- [parse_endpoint(endpoint.host_pattern)] do
        %{
          endpoint_id: Map.get(endpoint, :id),
          system_id: endpoint.external_system_id,
          environment_id: Map.get(endpoint, :environment_id),
          parsed: parsed,
          inserted_at: Map.get(endpoint, :inserted_at)
        }
      end

    %__MODULE__{index: Index.build(Enum.map(entries, &{&1.parsed, &1})), entries: entries}
  end

  @doc """
  The id of the system `host` (on `port`, `nil` when unknown) belongs to,
  or `nil`. `environment` is an environment id, or `:any` for traffic that
  carries none.
  """
  @spec system_for(t(), String.t() | nil, pos_integer() | nil, String.t() | :any) ::
          String.t() | nil
  def system_for(matcher, host, port \\ nil, environment \\ :any) do
    case endpoint_for(matcher, host, port, environment) do
      nil -> nil
      entry -> entry.system_id
    end
  end

  @doc "The winning endpoint entry for `host`, as `system_for/4` picks it, or `nil`."
  @spec endpoint_for(t(), String.t() | nil, pos_integer() | nil, String.t() | :any) ::
          entry() | nil
  def endpoint_for(%__MODULE__{index: index}, host, port \\ nil, environment \\ :any) do
    index
    |> Index.lookup(host, port)
    |> Enum.filter(&in_environment?(&1, environment))
    |> case do
      [] -> nil
      candidates -> Enum.min_by(candidates, &rank(&1, environment))
    end
  end

  @doc """
  An index for recorded traffic (no environment): each entry's value is
  `{rank, system_id}`, so the least of a host's candidates is the system
  `system_for/4` gives with `:any`. `Alternera.CallCounts` looks calls up
  in it on the proxy's path, where this module cannot be called.
  """
  @spec ranked_index(t()) :: Index.t()
  def ranked_index(%__MODULE__{entries: entries}),
    do: Index.build(Enum.map(entries, &{&1.parsed, {rank(&1, :any), &1.system_id}}))

  @doc "The entries of one system."
  @spec entries_of(t(), String.t()) :: [entry()]
  def entries_of(%__MODULE__{entries: entries}, system_id),
    do: Enum.filter(entries, &(&1.system_id == system_id))

  @doc "Every entry."
  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{entries: entries}), do: entries

  defp in_environment?(_entry, :any), do: true
  defp in_environment?(%{environment_id: nil}, _environment), do: true
  defp in_environment?(%{environment_id: id}, environment), do: id == environment

  # Lower sorts first.
  defp rank(%{parsed: {tier, value, port}} = entry, environment) do
    {
      if(tier == :exact, do: 0, else: 1),
      if(tier == :suffix, do: -byte_size(value), else: 0),
      if(port, do: 0, else: 1),
      environment_rank(entry.environment_id, environment),
      sortable_time(entry.inserted_at),
      entry.endpoint_id || ""
    }
  end

  defp environment_rank(nil, :any), do: 0
  defp environment_rank(_id, :any), do: 1
  defp environment_rank(nil, _environment), do: 1
  defp environment_rank(_id, _environment), do: 0

  defp sortable_time(nil), do: 0
  defp sortable_time(%DateTime{} = time), do: DateTime.to_unix(time, :microsecond)

  defp sortable_time(%NaiveDateTime{} = time),
    do: sortable_time(DateTime.from_naive!(time, "Etc/UTC"))
end
