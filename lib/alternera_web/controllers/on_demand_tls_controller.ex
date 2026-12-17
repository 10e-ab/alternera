defmodule AlterneraWeb.OnDemandTlsController do
  @moduledoc """
  Answers the web server in front of the UI whether it may issue a
  certificate for a name (`GET /on-demand-tls?domain=<name>`).

  `deploy/Caddyfile` has a fallback site that serves the UI under a
  certificate from Caddy's internal CA, issued during the handshake for the
  name the client asked for (`on_demand`). With nothing to ask, Caddy made and
  stored a certificate for every name any client put in its ClientHello: a
  key generation, a signature and files in the `caddy_data` volume per name,
  for as many names as someone cared to send. Caddy's `on_demand_tls { ask }`
  calls this route first, with the name in `domain`, and issues only on a
  200.

  A name is allowed when it is one this installation answers to:

    * an address of one of this host's interfaces (a client that connects by
      IP sends no name, and Caddy then asks for the address it was reached
      at). The app and Caddy share the host's network in
      `docker-compose.prod.yml`, so the interfaces are the same;
    * `localhost`;
    * the endpoint's own host (`PHX_HOST`).

  Everything else is a 403 (a request with no `domain` a 400), and Caddy
  turns anything but a 2xx into a failed handshake. A
  site with a real name and certificate is a drop-in under `deploy/caddy.d/`
  and never comes here.

  Unauthenticated and outside every pipeline, like `/up`: Caddy calls it on
  `http://127.0.0.1:4000`, which `force_ssl` excludes, with no session. The
  answer discloses nothing a caller does not hold already: it says yes only
  to a name the caller supplied and that already reaches this installation.
  A refusal is not logged: the names are a stranger's, at whatever rate the
  stranger chooses.
  """

  use AlterneraWeb, :controller

  require Logger

  def show(conn, params) do
    status =
      case Map.get(params, "domain") do
        name when is_binary(name) and name != "" -> if allowed?(name), do: 200, else: 403
        _ -> 400
      end

    conn
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, "")
  end

  @doc "Whether a certificate may be issued for `name`, by the rules above."
  @spec allowed?(term()) :: boolean()
  def allowed?(name) when is_binary(name) and name != "" do
    name = String.downcase(name)

    case :inet.parse_strict_address(String.to_charlist(name)) do
      {:ok, address} -> local_address?(address)
      {:error, _} -> name == "localhost" or name == endpoint_host()
    end
  end

  def allowed?(_name), do: false

  defp endpoint_host do
    case AlterneraWeb.Endpoint.config(:url)[:host] do
      host when is_binary(host) and host != "" -> String.downcase(host)
      _ -> nil
    end
  end

  defp local_address?(address) do
    loopback?(address) or address in interface_addresses()
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_address), do: false

  # Read per call: an interface can come and go, and Caddy asks once per new
  # name, then keeps the certificate.
  defp interface_addresses do
    case :inet.getifaddrs() do
      {:ok, interfaces} ->
        for {_name, options} <- interfaces, {:addr, address} <- options, do: address

      {:error, reason} ->
        Logger.error(
          "[OnDemandTls] cannot list this host's interface addresses: #{inspect(reason)}"
        )

        []
    end
  end
end
