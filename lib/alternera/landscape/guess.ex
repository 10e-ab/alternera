defmodule Alternera.Landscape.Guess do
  @moduledoc """
  What a host that no system claims probably is, for the Systems page's
  "Seen in traffic, not named yet" table and a system's "probably this
  system" list. A guess is only a suggestion beside the person's choice:

    * `{:part_of, system}`: the host shares its domain with the hosts of a
      system (`reports.erp.example.com` beside `api.erp.example.com`). The
      domain is the last two labels, or three when the last two look like
      a country's second level (`example.co.uk`).
    * `{:named_like, system}`: the first label of the host's domain is the
      system's key or name (`itab-cfg.ifs.cloud` for IFS), so a system
      with no endpoints yet is found too. Letters are compared without
      case, and only letters and digits of the name count (`My ERP` is
      `myerp`).
    * `{:new_system, pipeline_ids}`: pipelines run on calls to it, so it is
      something an integration talks to.
    * `:noise`: the name looks like telemetry, updates, a content network
      or a browser's background traffic.
    * `:unknown`: nothing to go by.

  The first that applies wins, in that order.
  """

  alias Alternera.HostPattern

  @noise ~r/(^|[.-])(telemetry|metrics|analytics|stats|update|updates|safebrowsing|gstatic|gvt1|fastly|cloudfront|akamai|akamaized|cdn|tracking|sentry|doubleclick|ocsp|crl|push|beacon|clients\d*|edgedl|ohttp)([.-]|$)/

  @type guess ::
          {:part_of, map()}
          | {:named_like, map()}
          | {:new_system, [String.t()]}
          | :noise
          | :unknown

  @doc """
  The guess for `host`. `systems` carry their endpoints (`host_pattern`);
  `pipeline_ids` are the pipelines that ran on calls to it.
  """
  @spec for_host(String.t(), [map()], [String.t()]) :: guess()
  def for_host(host, systems, pipeline_ids \\ []) do
    domain = domain(host)

    brand = domain && domain |> String.split(".") |> hd()

    cond do
      system = Enum.find(systems, &(domain && domain in system_domains(&1))) ->
        {:part_of, system}

      system = Enum.find(systems, &(brand && brand in system_names(&1))) ->
        {:named_like, system}

      pipeline_ids != [] ->
        {:new_system, pipeline_ids}

      Regex.match?(@noise, String.downcase(host)) ->
        :noise

      true ->
        :unknown
    end
  end

  @doc "The system a guess names, or `nil`."
  @spec system(guess()) :: map() | nil
  def system({kind, system}) when kind in [:part_of, :named_like], do: system
  def system(_guess), do: nil

  # A name of one letter would match too much.
  defp system_names(system) do
    [Map.get(system, :key), Map.get(system, :name)]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&(&1 |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")))
    |> Enum.filter(&(byte_size(&1) >= 2))
  end

  @doc "The domains of a system's endpoints."
  @spec system_domains(map()) :: [String.t()]
  def system_domains(%{endpoints: endpoints}) when is_list(endpoints) do
    endpoints
    |> Enum.flat_map(fn endpoint ->
      case HostPattern.parse(endpoint.host_pattern) do
        {:ok, {:exact, host, _port}} -> [domain(host)]
        {:ok, {:suffix, suffix, _port}} -> [domain(suffix)]
        _ -> []
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  def system_domains(_system), do: []

  @doc "The registrable domain of a host, as this module reads it, or `nil` for an address."
  @spec domain(String.t()) :: String.t() | nil
  def domain(host) do
    host = host |> String.trim_leading(".") |> String.downcase()

    if Regex.match?(~r/^[0-9.]+$|:/, host) do
      nil
    else
      labels = String.split(host, ".", trim: true)

      take =
        case Enum.reverse(labels) do
          [tld, second | _] when byte_size(tld) == 2 and byte_size(second) <= 3 -> 3
          _ -> 2
        end

      if length(labels) >= take, do: labels |> Enum.take(-take) |> Enum.join("."), else: host
    end
  end
end
