defmodule AlterneraProxy.PluginHosts.Endpoint do
  @moduledoc """
  The address of a plugin host's HTTP call channel, as a plugin host
  step writes it into a call's URL: `<scheme>://<host><suffix>:<port>/ops/<op>`,
  where `<host>` is the configured host's name, `<suffix>` its kind's
  (`.camel.internal`, `.command.internal`: `upstream_suffix/0` of the
  kind's plugin, `PluginHosts.Kind`) and `<port>` the loopback
  port a ready member announced in its hello (`PluginHosts.Host`).

  The kind's plugin claims the suffix (`Plugin.Provisional.Upstream`) and
  answers the proxy's questions about a name under it from here: `dial/2`,
  `127.0.0.1` when a ready member of that host listens on that port, and
  `tls/1`. Everything else is the proxy's (`AlterneraProxy.ReservedUpstreams`):
  the SSRF guard refuses the names to everyone, and only the step's
  own call (`Plugin.Provisional.Outbound` with `upstream:`) is dialed here,
  while its target is still the one the step addressed. A client of the
  forward door, a Request step, a pipeline that moved a call elsewhere, a
  reverse site and a replay all get the refusal, and the allowlist is not
  involved, so allowing one host does not open the loopback range to every
  tenant.

  The port is not the guard against a caller who learns it: each member
  requires the random token its start was handed (`ALTERNERA_HOST_TOKEN`) in
  `Alternera-Host-Token`. The token is one of the call's upstream headers,
  which the forwarder writes into the head as the request leaves for that
  member, so no pipeline step reads it and no recording keeps it.

  Over HTTPS the certificate is the member's own, minted by its `Host` at
  each start for the name above. No public root can vouch for it, and a
  tenant's verification settings do not apply: `tls/1` verifies the peer
  against exactly the certificates of that host's ready members.
  """

  alias AlterneraProxy.Plugin.Provisional.Upstream
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Pool

  @token_header "alternera-host-token"

  @doc "The request header that carries a member's token."
  @spec token_header() :: String.t()
  def token_header, do: @token_header

  @doc "The host name a call to `kind`'s plugin host `name` is addressed to."
  @spec host_name(module(), String.t()) :: String.t()
  def host_name(kind, name), do: name <> kind.upstream_suffix()

  @doc "The URL of operation `op` on a member listening on `port`."
  @spec url(module(), String.t(), :inet.port_number(), String.t(), String.t()) :: String.t()
  def url(kind, name, port, op, scheme \\ "http"),
    do: "#{scheme}://#{host_name(kind, name)}:#{port}/ops/#{URI.encode(op)}"

  @doc """
  The TLS options of a dial to `host`, one of `kind`'s names, a name under the suffix: `{:ok,
  opts}` pinned to that host's ready members, `{:error, :not_listening}`
  when none has a certificate.
  """
  @spec tls(module(), String.t()) :: {:ok, keyword()} | {:error, :not_listening}
  def tls(kind, host) when is_binary(host) do
    with {:ok, name} <- name_of(kind, host),
         [_ | _] = certs <- Pool.certs(name, registry: PluginHosts.pool_registry(kind)) do
      {:ok,
       [
         verify: :verify_peer,
         cacerts: certs,
         verify_fun: {&pinned/3, certs},
         server_name_indication: String.to_charlist(host_name(kind, name))
       ]}
    else
      [] -> {:error, :not_listening}
      {:error, _reason} = error -> error
    end
  end

  # `:ssl` calls a self-signed peer bad whatever `cacerts` holds. Being one of
  # exactly these certificates is the whole check: each was minted for this
  # host's name by this node.
  defp pinned(cert, {:bad_cert, :selfsigned_peer}, certs) do
    if :public_key.pkix_encode(:OTPCertificate, cert, :otp) in certs,
      do: {:valid, certs},
      else: {:fail, :selfsigned_peer}
  end

  defp pinned(_cert, {:bad_cert, reason}, _certs), do: {:fail, reason}
  defp pinned(_cert, {:extension, _extension}, certs), do: {:unknown, certs}
  defp pinned(_cert, _valid, certs), do: {:valid, certs}

  @doc """
  Where to dial `host`, a name under `kind`'s suffix, on `port`: `{:ok,
  [{127, 0, 0, 1}]}` when a ready member of the named host listens there,
  `{:error, :not_listening}` when none does.
  """
  @spec dial(module(), String.t(), :inet.port_number()) ::
          {:ok, [:inet.ip_address(), ...]} | {:error, :not_listening}
  def dial(kind, host, port) when is_binary(host) and is_integer(port) do
    with {:ok, name} <- name_of(kind, host) do
      if Pool.listening?(name, port, registry: PluginHosts.pool_registry(kind)),
        do: {:ok, [{127, 0, 0, 1}]},
        else: {:error, :not_listening}
    end
  end

  # The proxy hands only names under the kind's suffix, normalized
  # (`Plugin.Provisional.Upstream.normalize/1`); a bare suffix, or another kind's name, names no host.
  defp name_of(kind, host) do
    host = Upstream.normalize(host)
    suffix = kind.upstream_suffix()

    case String.ends_with?(host, suffix) and String.replace_suffix(host, suffix, "") do
      name when is_binary(name) and name != "" -> {:ok, name}
      _none -> {:error, :not_listening}
    end
  end
end
