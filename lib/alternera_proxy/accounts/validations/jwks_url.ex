defmodule AlterneraProxy.Accounts.Validations.JwksUrl do
  @moduledoc """
  Refuses a trusted issuer's `jwks_url` that is not `https://` with a host.
  The keys it serves decide who signs in, so a key set fetched in the clear
  could be swapped on the way. Plain `http://` is accepted for a loopback
  host only (`localhost`, `127.0.0.1`, `::1`): a provider on the same machine.
  """
  use Ash.Resource.Validation

  @loopback ["localhost", "127.0.0.1", "::1", "[::1]"]

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :jwks_url) do
      nil -> :ok
      url -> check(URI.parse(url))
    end
  end

  defp check(%URI{scheme: "https", host: host}) when is_binary(host) and host != "", do: :ok
  defp check(%URI{scheme: "http", host: host}) when host in @loopback, do: :ok

  defp check(_uri),
    do: {:error, field: :jwks_url, message: "must be an https:// URL (http:// only on loopback)"}
end
