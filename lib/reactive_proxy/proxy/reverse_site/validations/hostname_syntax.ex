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

  Does not normalize/mutate the changeset — `ReverseSite.Changes.ManageHostnames`
  does the actual normalization when building the child rows. This
  validation exists purely to reject bad syntax with a `422
  invalid_hostname` before any database work happens.
  """
  use Ash.Resource.Validation

  alias ReactiveProxy.Proxy.ReverseSite.Errors.InvalidHostname

  @label_re ~r/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/

  # RFC 1035 §2.3.4: a full domain name is limited to 253 visible octets.
  # Without this bound a many-label hostname passes the per-label checks and
  # only fails later, at the database column, as an opaque 500.
  @max_hostname_bytes 253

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
    if valid?(hostname) do
      nil
    else
      {:error, InvalidHostname.exception(hostname: hostname)}
    end
  end

  defp normalize(hostname) do
    hostname
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> String.trim_trailing(".")
  end

  defp valid?(hostname) when byte_size(hostname) == 0, do: false
  defp valid?(hostname) when byte_size(hostname) > @max_hostname_bytes, do: false

  defp valid?(hostname) do
    case String.split(hostname, ".") do
      ["*" | rest] when rest != [] -> Enum.all?(rest, &label_valid?/1)
      labels -> Enum.all?(labels, &label_valid?/1) and "*" not in labels
    end
  end

  defp label_valid?(label), do: Regex.match?(@label_re, label)
end
