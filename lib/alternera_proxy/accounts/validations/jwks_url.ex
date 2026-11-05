defmodule AlterneraProxy.Accounts.Validations.JwksUrl do
  @moduledoc """
  Refuses a trusted issuer's `jwks_url` or `introspection_url` that is not
  `https://` with a host. The keys a key set serves and the answers an
  introspection endpoint gives decide who signs in, and an introspection
  call carries the token and the proxy's own credentials, so neither may go
  in the clear. Plain `http://` is accepted for a loopback host only
  (`localhost`, `127.0.0.1`, `::1`): a provider on the same machine.
  """
  use Ash.Resource.Validation

  @loopback ["localhost", "127.0.0.1", "::1", "[::1]"]

  @impl true
  def validate(changeset, _opts, _context) do
    Enum.find_value([:jwks_url, :introspection_url], :ok, fn field ->
      case Ash.Changeset.get_attribute(changeset, field) do
        nil -> nil
        url -> check(field, URI.parse(url))
      end
    end)
  end

  defp check(_field, %URI{scheme: "https", host: host}) when is_binary(host) and host != "",
    do: nil

  defp check(_field, %URI{scheme: "http", host: host}) when host in @loopback, do: nil

  defp check(field, _uri),
    do: {:error, field: field, message: "must be an https:// URL (http:// only on loopback)"}
end
