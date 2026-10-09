defmodule ReactiveProxy.Proxy.ReverseSite.Validations.HostnameSyntax do
  @moduledoc """
  Validates every entry in the `hostnames` argument (when present — on
  `:update` it is optional, meaning "leave hostnames unchanged"):

    * normalized form (lowercase, trailing dot stripped) must split into
      valid DNS labels (`[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?`) and stay
      within the RFC 1035 253-octet total-length bound
    * a leading `*.` wildcard label is allowed ONLY as the very first
      label — `*.acme.example` is valid, `api.*.acme.example` is not,
      because `*` never satisfies the label regex once it's not stripped
      as a leading wildcard.
    * a wildcard needs at least two labels after the `*.`: `*.example.com`
      is valid, `*.com` is not. Hostnames are unique across the whole
      installation and the first claim wins, so a one-label wildcard would
      take a whole top-level domain from every other tenant. There is no
      public-suffix list, so `*.co.uk` still passes; the rule bounds the
      claim, it does not name which suffixes are public.
    * an address is not a hostname: a name whose last label is a number
      (`192.0.2.1`, `127.1`) is refused. No DNS name ends in a numeric
      label, and such a claim would answer for whoever reaches the node by
      that address.
    * the hostname the application itself is served on (the endpoint's
      `url: [host: ...]`, `PHX_HOST`) is reserved, and so is a wildcard
      that covers it. Cookies are scoped by host and not by port, so a site
      under that name on the reverse listeners would be handed the
      dashboard's session cookies. `localhost` as the endpoint's host of a
      build that was given no `PHX_HOST` (development, the test build) is
      not reserved: it is the name local tools and the conformance suites
      register for their own sites. An operator who set `PHX_HOST=localhost`
      (a local tunnel, a port-forward) serves the dashboard there on
      purpose, and it is reserved like any other hostname.

  The syntax is `ReactiveProxy.HostPattern`'s, restricted to its exact and
  suffix tiers (`HostPattern.validate/2`); the wildcard minimum, the
  address rule and the reserved name are this adopter's own, on top.

  Does not normalize/mutate the changeset — `ReverseSite.Changes.ManageHostnames`
  does the actual normalization when building the child rows. This
  validation exists purely to reject bad syntax with a `422
  invalid_hostname` before any database work happens.
  """
  use Ash.Resource.Validation

  require Logger

  alias ReactiveProxy.HostPattern
  alias ReactiveProxy.Proxy.ReverseSite.Errors.InvalidHostname

  @label_re ~r/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/

  # RFC 1035 §2.3.4: a full domain name is limited to 253 visible octets.
  # Without this bound a many-label hostname passes the per-label checks and
  # only fails later, at the database column, as an opaque 500.
  @max_hostname_bytes 253

  # Labels a wildcard must have after its `*.`; see the moduledoc.
  @min_wildcard_labels 2

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_argument(changeset, :hostnames) do
      nil ->
        :ok

      hostnames ->
        hostnames
        |> Enum.map(&normalize/1)
        |> Enum.find_value(:ok, &check/1)
    end
  end

  defp check(hostname) do
    case verdict(hostname, control_plane_host()) do
      :ok ->
        nil

      {:error, reason} ->
        Logger.warning("Refused reverse site hostname #{inspect(hostname)}: #{reason}")
        {:error, InvalidHostname.exception(hostname: hostname, reason: reason)}
    end
  end

  defp normalize(hostname) do
    hostname
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> String.trim_trailing(".")
  end

  # The endpoint's host in a build that was given no `PHX_HOST`. A release
  # falls back to `example.com`, never to this, so `localhost` with no
  # `PHX_HOST` in the environment is the development or test default.
  @unconfigured_host "localhost"

  @doc """
  The hostname the application is served on, normalized, or nil when none
  is configured: the endpoint's host is unset or empty, or it is
  `localhost` and no `PHX_HOST` was given. Read from the endpoint's
  application environment, which `config/runtime.exs` fills from `PHX_HOST`
  before anything starts.
  """
  @spec control_plane_host() :: String.t() | nil
  def control_plane_host do
    with config when is_list(config) <-
           Application.get_env(:reactive_proxy, ReactiveProxyWeb.Endpoint),
         host when is_binary(host) and host != "" <- get_in(config, [:url, :host]),
         host = normalize(host),
         true <- host != @unconfigured_host or host_set_by_operator?() do
      host
    else
      _ -> nil
    end
  end

  defp host_set_by_operator?, do: System.get_env("PHX_HOST") not in [nil, ""]

  @doc false
  # `hostname` is already normalized. Public for the tests of the reserved
  # name, which cannot change the endpoint's configuration.
  @spec verdict(String.t(), String.t() | nil) :: :ok | {:error, atom()}
  def verdict(hostname, _reserved) when byte_size(hostname) == 0, do: {:error, :syntax}

  def verdict(hostname, _reserved) when byte_size(hostname) > @max_hostname_bytes,
    do: {:error, :syntax}

  def verdict(hostname, reserved) do
    # The shared grammar first (`HostPattern`, exact names and `*.suffix`
    # only); a name it reads with a port or as an address literal is still
    # refused by the label checks below. A name it refuses keeps the reason
    # these rules give (`*.0.2.1` is an address), else it is `:syntax`.
    case HostPattern.validate(hostname, tiers: [:exact, :suffix]) do
      :ok ->
        site_verdict(hostname, reserved)

      {:error, _syntax_or_tier} ->
        case site_verdict(hostname, reserved) do
          :ok -> {:error, :syntax}
          refused -> refused
        end
    end
  end

  defp site_verdict(hostname, reserved) do
    case String.split(hostname, ".") do
      ["*" | rest] when rest != [] -> wildcard_verdict(rest, reserved)
      labels -> plain_verdict(hostname, labels, reserved)
    end
  end

  defp wildcard_verdict(rest, reserved) do
    cond do
      not Enum.all?(rest, &label_valid?/1) -> {:error, :syntax}
      length(rest) < @min_wildcard_labels -> {:error, :wildcard_too_broad}
      address?(rest) -> {:error, :address}
      covers?(rest, reserved) -> {:error, :reserved}
      true -> :ok
    end
  end

  defp plain_verdict(hostname, labels, reserved) do
    cond do
      "*" in labels or not Enum.all?(labels, &label_valid?/1) -> {:error, :syntax}
      address?(labels) -> {:error, :address}
      hostname == reserved -> {:error, :reserved}
      true -> :ok
    end
  end

  defp address?(labels), do: Regex.match?(~r/^[0-9]+$/, List.last(labels))

  # `*.suffix` covers a name with at least one label in front of the suffix.
  defp covers?(_suffix_labels, nil), do: false

  defp covers?(suffix_labels, reserved),
    do: String.ends_with?(reserved, "." <> Enum.join(suffix_labels, "."))

  defp label_valid?(label), do: Regex.match?(@label_re, label)
end
