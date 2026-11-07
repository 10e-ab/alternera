defmodule AlterneraProxy.SsrfProtection do
  import Bitwise

  @moduledoc """
  SSRF (Server-Side Request Forgery) protection for the proxy server.

  This module validates destination hosts to prevent the proxy from being used
  to access internal/private network resources or cloud metadata services.

  ## Security Rationale

  Without SSRF protection, an attacker could use the proxy to:
  - Access internal services (databases, APIs, etc.)
  - Access cloud metadata services to steal credentials (169.254.169.254)
  - Scan internal networks
  - Bypass firewall rules

  ## Implementation

  This module:
  1. Resolves hostnames to IP addresses
  2. Blocks private IP ranges (RFC 1918, RFC 4193)
  3. Blocks loopback addresses (127.0.0.0/8, ::1)
  4. Blocks link-local addresses (169.254.0.0/16, fe80::/10)
  5. Blocks cloud metadata services
  6. Optionally allows certain hosts via allowlist

  A name an installed plugin claims (`AlterneraProxy.ReservedUpstreams`, a
  suffix under `.internal`) is refused before any of that, allowlisted or
  not, at every entry point: `:reserved_upstream_name`. Only a plugin's own
  call dials one, through `resolve_upstream/4` with `:reserved`, at the
  addresses the plugin names.

  ## The check and the dial share one lookup

  `resolve_connection/3` looks the name up once and answers with the
  addresses it checked, and the caller dials those (`connect_tcp/4`,
  `dial/3`), keeping the name for SNI, certificate verification and the
  `Host` header. There is no entry point that only says yes or no: a caller
  that checked a name and then dialed the name resolved it a second time,
  and the second answer is the one that was connected to.
  """

  require Logger

  alias AlterneraProxy.ReservedUpstreams
  alias AlterneraProxy.SsrfAllowlist

  @doc """
  The hosts exempt from the address check: the configured list
  (`:ssrf_connect_allowlist`, `SSRF_CONNECT_ALLOWLIST`) and, while the
  `:multi_user` licensing gate is on, the list saved on Admin → Allowed addresses
  (`AlterneraProxy.SsrfAllowlist.effective/0`). No database read: the
  saved list is a `:persistent_term` snapshot. Every caller that dials or
  checks a target passes this as `:allowlist`.
  """
  @spec allowlist() :: [String.t()]
  def allowlist, do: SsrfAllowlist.effective()

  @typedoc """
  What a caller hands to `:gen_tcp.connect/4` as the address: an address
  that passed the check, or the hostname itself for a dial the check does
  not apply to (an allowlisted host on the forward path).
  """
  @type dial_target :: :inet.ip_address() | charlist()

  @doc """
  Checks whether a connection to the given host and port is allowed, and
  answers with the addresses to dial.

  Returns:
  - `{:ok, targets}` if the connection is safe. For a checked host these are
    its IPv4 addresses, in resolver order: the ones `:gen_tcp.connect/4`
    would walk for the name. Its IPv6 addresses are checked as well and are
    not dialed, as before. For an allowlisted host it is the name, which is
    not looked up here.
  - `{:error, reason}` if the connection should be blocked

  Options: `:allowlist` (hosts that skip the check) and `:resolver`, a
  `(charlist, :inet | :inet6 -> {:ok, [address]} | {:error, term})` that
  defaults to `:inet.getaddrs/2` (the unit tests pass their own).

  ## Examples

      iex> SsrfProtection.resolve_connection("8.8.8.8", 443)
      {:ok, [{8, 8, 8, 8}]}

      iex> SsrfProtection.resolve_connection("127.0.0.1", 80)
      {:error, :loopback_address}

      iex> SsrfProtection.resolve_connection("169.254.169.254", 80)
      {:error, :metadata_service}
  """
  @spec resolve_connection(String.t(), :inet.port_number() | String.t(), keyword()) ::
          {:ok, [dial_target(), ...]} | {:error, atom()}
  def resolve_connection(host, port, opts \\ []) do
    with :ok <- validate_port(port),
         :ok <- refuse_reserved(host) do
      resolve_targets(host, opts)
    end
  end

  @doc """
  The check of a pooled upstream dial, by what vouches for its target:
  `false` for a client's target (`resolve_connection/3`), `true` for a
  reverse site's own upstream (`resolve_reverse_upstream/3`), `:reserved`
  for a plugin's own call to a name it claims (`ReservedUpstreams.dial/2`:
  the addresses the plugin names, loopback included, and nothing for a name
  nobody claims). Takes the options of `resolve_connection/3`.
  """
  @spec resolve_upstream(
          String.t(),
          :inet.port_number() | String.t(),
          boolean() | :reserved,
          keyword()
        ) :: {:ok, [dial_target(), ...]} | {:error, atom()}
  def resolve_upstream(host, port, :reserved, _opts) do
    case ReservedUpstreams.dial(host, port) do
      :not_reserved -> {:error, :not_reserved_upstream}
      answer -> answer
    end
  end

  def resolve_upstream(host, port, true, opts), do: resolve_reverse_upstream(host, port, opts)
  def resolve_upstream(host, port, false, opts), do: resolve_connection(host, port, opts)

  @doc """
  The check for a reverse site's own upstream, answering with the addresses
  to dial.

  A site fronts whatever its tenant admin typed, so the upstream gets the
  same check as a client's target, with two differences. An allowlisted host
  is still looked up and is dialed at the addresses that were looked up, and
  a link-local or metadata address among them refuses it: the allowlist is
  how an installation fronts a service on loopback or a private network, and
  nothing a site fronts lives on the metadata address. Takes the options of
  `resolve_connection/3`.
  """
  @spec resolve_reverse_upstream(String.t(), :inet.port_number() | String.t(), keyword()) ::
          {:ok, [dial_target(), ...]} | {:error, atom()}
  def resolve_reverse_upstream(host, port, opts \\ []) do
    with :ok <- validate_port(port),
         :ok <- refuse_reserved(host) do
      resolver = Keyword.get(opts, :resolver, &:inet.getaddrs/2)

      case resolve_host(host, resolver) do
        {:ok, ipv4_addrs, ipv6_addrs} ->
          case first_refusal(ipv4_addrs ++ ipv6_addrs, reverse_upstream_check(host, opts)) do
            :ok -> {:ok, ipv4_addrs}
            error -> error
          end

        {:error, reason} ->
          Logger.warning("Failed to resolve reverse upstream #{host}: #{inspect(reason)}")
          {:error, :dns_resolution_failed}
      end
    end
  end

  @doc """
  What `resolve_reverse_upstream/3` would answer for an upstream written as
  an address, without a lookup: the check a site's upstream gets when it is
  saved. A name passes here and is checked when it is dialed, since what it
  resolves to can change after the save; a name a plugin claims is refused.
  The address is read the way the dial reads it, so `127.1` is `127.0.0.1`.
  """
  @spec check_reverse_upstream_literal(String.t(), keyword()) :: :ok | {:error, atom()}
  def check_reverse_upstream_literal(host, opts \\ []) when is_binary(host) do
    with :ok <- refuse_reserved(host) do
      case :inet.parse_address(String.to_charlist(host)) do
        {:ok, ip} -> reverse_upstream_check(host, opts).(ip)
        {:error, _not_an_address} -> :ok
      end
    end
  end

  # A plugin's name: only its own call dials it (`resolve_upstream/4`).
  defp refuse_reserved(host) do
    if ReservedUpstreams.reserved?(host), do: {:error, :reserved_upstream_name}, else: :ok
  end

  # The dial target of an allowlisted host on the forward path: the name
  # itself, resolved by the dial.
  defp unchecked_target(host) when is_binary(host), do: [String.to_charlist(host)]

  @doc """
  `:gen_tcp.connect/4` over the targets `resolve_connection/3` answered with.
  See `dial/3`.
  """
  @spec connect_tcp([dial_target(), ...], :inet.port_number(), list(), timeout()) ::
          {:ok, :gen_tcp.socket()} | {:error, term()}
  def connect_tcp(targets, port, socket_opts, timeout) do
    dial(targets, timeout, fn target, remaining ->
      :gen_tcp.connect(target, port, socket_opts, remaining)
    end)
  end

  @doc """
  Runs `connect` against each target in turn until one connects, the way
  `:gen_tcp.connect/4` walks the addresses of a name: the next one is tried
  when one fails, `timeout` bounds all the attempts together, and the last
  error is the answer when none connects. `connect` receives the target and
  the time that is left.
  """
  @spec dial([dial_target(), ...], timeout(), (dial_target(), timeout() ->
                                                 {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def dial([first | rest], timeout, connect) when is_function(connect, 2) do
    deadline = dial_deadline(timeout)

    case connect.(first, timeout) do
      {:error, _} = error -> dial_next(rest, deadline, connect, error)
      connected -> connected
    end
  end

  defp dial_next([], _deadline, _connect, last_error), do: last_error

  defp dial_next([target | rest], deadline, connect, last_error) do
    case time_left(deadline) do
      0 ->
        last_error

      left ->
        case connect.(target, left) do
          {:error, _} = error -> dial_next(rest, deadline, connect, error)
          connected -> connected
        end
    end
  end

  defp dial_deadline(:infinity), do: :infinity
  defp dial_deadline(ms), do: System.monotonic_time(:millisecond) + ms

  defp time_left(:infinity), do: :infinity
  defp time_left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp validate_port(port) do
    with {:ok, _port} <- port_number(port), do: :ok
  end

  @doc """
  A dial's port as a number: an integer in 1..65535, or a string of digits
  that reads as one. `{:error, :invalid_port}` for anything else.
  """
  @spec port_number(term()) :: {:ok, :inet.port_number()} | {:error, :invalid_port}
  def port_number(port) when is_integer(port) and port > 0 and port <= 65_535, do: {:ok, port}

  def port_number(port) when is_binary(port) do
    case Integer.parse(port) do
      {port_int, ""} -> port_number(port_int)
      _ -> {:error, :invalid_port}
    end
  end

  def port_number(_), do: {:error, :invalid_port}

  # The allowlist is consulted first (callers pass `:ssrf_connect_allowlist`;
  # dev and test list loopback there). Everything else is looked up ONCE:
  # the answers are checked, and the same answers are what the caller dials.
  defp resolve_targets(host, opts) do
    if allowed_by_config?(host, opts) do
      {:ok, unchecked_target(host)}
    else
      resolver = Keyword.get(opts, :resolver, &:inet.getaddrs/2)

      case resolve_host(host, resolver) do
        {:ok, ipv4_addrs, ipv6_addrs} ->
          # Every answer is checked - if any is private, block the request.
          # The IPv4 answers are the ones a dial walks.
          case first_refusal(ipv4_addrs ++ ipv6_addrs, &validate_ip/1) do
            :ok -> {:ok, ipv4_addrs}
            error -> error
          end

        {:error, reason} ->
          Logger.warning("Failed to resolve host #{host}: #{inspect(reason)}")
          # If we can't resolve the host, it's safer to block it
          {:error, :dns_resolution_failed}
      end
    end
  end

  defp first_refusal(ip_addresses, check) do
    Enum.reduce_while(ip_addresses, :ok, fn ip, _acc ->
      case check.(ip) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The per-address check of a reverse upstream: the whole of `validate_ip/1`,
  # or for an allowlisted host only its link-local and metadata refusals.
  defp reverse_upstream_check(host, opts) do
    if allowed_by_config?(host, opts),
      do: &validate_allowlisted_upstream_ip/1,
      else: &validate_ip/1
  end

  defp validate_allowlisted_upstream_ip(ip) do
    case validate_ip(ip) do
      {:error, reason} when reason in [:link_local, :metadata_service] -> {:error, reason}
      _other -> :ok
    end
  end

  # Whether the host is on the allowlist, compared as written but without
  # case: DNS names are case-insensitive, so `Mule.local` is the name a
  # `mule.local` entry allows (the Admin → Allowed addresses page saves entries in
  # lowercase), and an IP literal has no case to differ in.
  defp allowed_by_config?(host, opts) do
    host = String.downcase(host)
    Enum.any?(Keyword.get(opts, :allowlist, []), &(String.downcase(&1) == host))
  end

  # Resolve hostname to IP addresses
  defp resolve_host(host, resolver) when is_binary(host) do
    charlist_host = String.to_charlist(host)

    case resolver.(charlist_host, :inet) do
      {:ok, ipv4_addrs} ->
        # Also try IPv6
        case resolver.(charlist_host, :inet6) do
          {:ok, ipv6_addrs} ->
            {:ok, ipv4_addrs, ipv6_addrs}

          {:error, _} ->
            # IPv6 resolution failed, but IPv4 succeeded
            {:ok, ipv4_addrs, []}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Validate that an IP address is not private/internal
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp validate_ip({a, b, c, d})
       when is_integer(a) and is_integer(b) and is_integer(c) and
              is_integer(d) do
    cond do
      # "This network": 0.0.0.0/8. MUST be blocked, and MUST come before the
      # loopback arm is reached by anything: Linux routes a connect() to
      # 0.0.0.0 (and to the short forms `0`, `0.0.0.0`) at 127.0.0.1, so
      # allowing it is a loopback reach that never touches the `a == 127` arm.
      a == 0 ->
        {:error, :loopback_address}

      # Loopback: 127.0.0.0/8
      a == 127 ->
        {:error, :loopback_address}

      # Private: 10.0.0.0/8
      a == 10 ->
        {:error, :private_ip}

      # Carrier-grade NAT: 100.64.0.0/10 — routable-looking but internal in
      # carrier and container environments.
      a == 100 and b >= 64 and b <= 127 ->
        {:error, :private_ip}

      # IETF protocol assignments: 192.0.0.0/24
      a == 192 and b == 0 and c == 0 ->
        {:error, :reserved_address}

      # Benchmarking: 198.18.0.0/15 — appliance/test networks.
      a == 198 and b >= 18 and b <= 19 ->
        {:error, :reserved_address}

      # Documentation ranges (TEST-NET-1/2/3). Never a legitimate upstream.
      (a == 192 and b == 0 and c == 2) or
        (a == 198 and b == 51 and c == 100) or
          (a == 203 and b == 0 and c == 113) ->
        {:error, :reserved_address}

      # Private: 172.16.0.0/12
      a == 172 and b >= 16 and b <= 31 ->
        {:error, :private_ip}

      # Private: 192.168.0.0/16
      a == 192 and b == 168 ->
        {:error, :private_ip}

      # Link-local (APIPA): 169.254.0.0/16
      # This includes AWS metadata service: 169.254.169.254
      a == 169 and b == 254 ->
        if c == 169 and d == 254 do
          {:error, :metadata_service}
        else
          {:error, :link_local}
        end

      # Broadcast: 255.255.255.255
      a == 255 and b == 255 and c == 255 and d == 255 ->
        {:error, :broadcast_address}

      # Multicast: 224.0.0.0/4
      a >= 224 and a <= 239 ->
        {:error, :multicast_address}

      # Reserved for future use: 240.0.0.0/4
      a >= 240 ->
        {:error, :reserved_address}

      # Allow all other addresses
      true ->
        :ok
    end
  end

  # IPv6 validation
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp validate_ip({a, b, c, d, e, f, g, h})
       when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) and
              is_integer(e) and is_integer(f) and is_integer(g) and is_integer(h) do
    cond do
      # IPv4-mapped (::ffff:0:0/96) and IPv4-compatible (::/96) addresses carry
      # an embedded IPv4 address in the low 32 bits. Re-validate them as IPv4
      # so every rule above applies — without this, `::ffff:127.0.0.1` matches
      # none of the IPv6 arms below (it is not the exact `::1` tuple, and the
      # masks all fail on a == 0) and falls through to `:ok`.
      #
      # This arm is also what refuses `::` and `::1`: both have f == 0, so they
      # recurse as {0,0,0,0} and {0,0,0,1}, which the IPv4 `a == 0` arm answers
      # with :loopback_address — the same error a dedicated arm would give, by
      # the same reasoning (Linux routes both to 127.0.0.1). Keeping separate
      # `::`/`::1` clauses here would be dead code that has to agree with a
      # rule stated elsewhere. Narrowing this arm to `f == 0xFFFF` therefore
      # loses three refusals at once, not one: the IPv4-compatible range
      # (`::192.168.0.1`) matches no IPv6 arm below either.
      a == 0 and b == 0 and c == 0 and d == 0 and e == 0 and (f == 0xFFFF or f == 0) ->
        validate_ip({g >>> 8, g &&& 0xFF, h >>> 8, h &&& 0xFF})

      # NAT64 well-known prefix: 64:ff9b::/96 — embeds an IPv4 address that a
      # translating gateway will dial, so validate the embedded address.
      a == 0x0064 and b == 0xFF9B and c == 0 and d == 0 and e == 0 and f == 0 ->
        validate_ip({g >>> 8, g &&& 0xFF, h >>> 8, h &&& 0xFF})

      # NAT64 local-use prefix: 64:ff9b:1::/48 (RFC 8215). Where the IPv4
      # address sits inside it depends on the prefix length the operator of
      # the gateway chose, so there is no one embedded address to check;
      # the prefix is local-use by definition and is refused whole.
      a == 0x0064 and b == 0xFF9B and c == 0x0001 ->
        {:error, :reserved_address}

      # 6to4: 2002::/16 — the next 32 bits are the IPv4 address a relay
      # delivers to.
      a == 0x2002 ->
        validate_ip({b >>> 8, b &&& 0xFF, c >>> 8, c &&& 0xFF})

      # Teredo: 2001::/32 — the last 32 bits are the client's IPv4 address,
      # inverted.
      a == 0x2001 and b == 0 ->
        client_hi = bxor(g, 0xFFFF)
        client_lo = bxor(h, 0xFFFF)
        validate_ip({client_hi >>> 8, client_hi &&& 0xFF, client_lo >>> 8, client_lo &&& 0xFF})

      # Link-local: fe80::/10
      (a &&& 0xFFC0) == 0xFE80 ->
        {:error, :link_local}

      # The EC2 metadata service over IPv6: fd00:ec2::254. It sits in the ULA
      # range below; it is named so that an allowlisted reverse upstream,
      # which may be private, is still refused there.
      {a, b, c, d, e, f, g, h} == {0xFD00, 0x0EC2, 0, 0, 0, 0, 0, 0x0254} ->
        {:error, :metadata_service}

      # Unique local addresses (ULA): fc00::/7
      (a &&& 0xFE00) == 0xFC00 ->
        {:error, :private_ip}

      # Multicast: ff00::/8
      (a &&& 0xFF00) == 0xFF00 ->
        {:error, :multicast_address}

      # Allow all other IPv6 addresses
      true ->
        :ok
    end
  end

  defp validate_ip(_), do: {:error, :invalid_ip}
end
