defmodule AlterneraProxy.Plugin.Provisional.Upstream do
  @moduledoc """
  Provisional: added for plugins that run processes of their own, and a
  change to it needs a changelog line but no new major
  (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do with the
  context's `:provisional?` key.

  A plugin that serves its steps from processes of its own on this node (a
  pool of OS processes behind loopback ports, say) claims a host suffix, and
  the proxy then treats every name under it as that plugin's:

    * the SSRF guard refuses the names to everyone, a client of either door,
      a reverse site, a Request step, a replay;
    * a call the plugin makes itself (`Plugin.Provisional.Outbound.call/3`
      with `:upstream`) to one of them is dialed where `c:dial/2` says, which
      may be loopback, and gets the TLS options `c:tls/1` gives instead of the
      tenant's verification settings.

  The suffix must sit under `.internal`, the top-level domain reserved for
  private use, so a plugin can never take a name that resolves on the public
  internet. Two installed plugins may not claim the same suffix, or one that
  ends with the other's: the proxy refuses to start.

  The exemption belongs to the call, not to the name. A forward pipeline may
  move a plugin's call to another host; that request is then an ordinary one,
  checked by the guard and sent without the call's `:upstream` headers. And a
  plugin installed in the proxy can call anything the proxy can: the guard
  keeps tenants and their clients away from the plugin's processes, not the
  plugin away from the network.
  """

  @doc """
  The suffix the plugin claims, with its leading dot: `".camel.internal"`.
  Compared case-insensitively, against the name without a trailing dot.
  """
  @callback upstream_suffix() :: String.t()

  @doc """
  Where to dial `host` (a name under the suffix) on `port`: the addresses,
  tried in order, or an error that fails the call before anything is sent
  (`:not_listening` when nothing of the plugin's serves that name and port).
  Called on every dial of one of the plugin's calls, so it reads what it
  needs from memory.
  """
  @callback dial(host :: String.t(), port :: :inet.port_number()) ::
              {:ok, [:inet.ip_address(), ...]} | {:error, atom()}

  @doc """
  The `:ssl` options of a TLS dial to `host`, verification included: the
  tenant's settings and the installation's trusted roots do not apply. Without
  this callback a call over `https` to the plugin's names fails `:no_tls`.
  """
  @callback tls(host :: String.t()) :: {:ok, keyword()} | {:error, atom()}

  @optional_callbacks tls: 1

  @doc """
  Whether `suffix` is one a plugin may claim: starts with a dot, ends with
  `.internal`, at least one label before it, each a DNS label of letters,
  digits and hyphens, all lower case.
  """
  @spec valid_suffix?(term()) :: boolean()
  def valid_suffix?("." <> rest = suffix) when byte_size(suffix) <= 253 do
    labels = String.split(rest, ".")

    match?([_, _ | _], labels) and List.last(labels) == "internal" and
      Enum.all?(labels, &Regex.match?(~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/, &1))
  end

  def valid_suffix?(_suffix), do: false

  @doc """
  `host` as the proxy compares it with a suffix: lower case, without a
  trailing dot.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(host) when is_binary(host),
    do: host |> String.downcase() |> String.trim_trailing(".")
end
