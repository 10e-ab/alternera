defmodule Alternera.SSL.KeyExchangePolicy do
  @moduledoc """
  A tenant's post-quantum key-exchange policy, and what it means for one
  TLS leg.

  The policy has one setting per direction, `:upstream` (connections the
  proxy dials) and `:client` (connections clients open to the proxy):

    * `:prefer`: what OTP does by default, and what the proxy did before the
      policy existed. The hybrid groups are offered first, and a peer that
      cannot use them gets a classical key exchange.
    * `:require`: only the hybrid groups and TLS 1.3. With report-only on
      (the default when Require is chosen), connections still go through
      and are recorded as *would refuse*; with it off, a peer that cannot
      agree a hybrid group is refused.

  Exceptions name a host pattern (an exact host or `*.domain`, as in the
  verification skip list) and a direction, with a reason, and replace the
  tenant setting for a host they match:

    * `"allow_classical"`: Prefer, exempt from Require.
    * `"classical_only"`: never offer a hybrid group (a peer that breaks on
      the larger hello). This is the only way to turn post-quantum off, and
      only for a host, never tenant-wide.
    * `"require"`: Require, enforced, whatever report-only says.

  An exact host's exception wins over a wildcard; among wildcards the
  longest pattern wins.

  `mode/3` gives a leg's effective mode, `:prefer`, `:report`, `:require` or
  `:classical_only`, read from the settings cache (`Alternera.Settings`);
  `upstream_ssl_options/2` and `server_ssl_options/2` turn it into `:ssl`
  options; `would_refuse?/2` says whether a connection that went through
  under `:report` would have been refused.
  """

  require Logger

  alias Alternera.Accounts.KeyExchangeExceptions
  alias Alternera.SSL.HostnameMatcher
  alias Alternera.SSL.KeyExchange

  # The hybrid groups, best first: a classical curve plus ML-KEM. The pure
  # ML-KEM groups are post-quantum too, but Require asks for a hybrid, which
  # stays as strong as the classical curve if ML-KEM is ever broken.
  @hybrid_groups [:x25519mlkem768, :secp256r1mlkem768, :secp384r1mlkem1024]

  @type direction :: :upstream | :client
  @type mode :: :prefer | :report | :require | :classical_only

  @doc "The directions an exception can name."
  @spec directions() :: [String.t()]
  defdelegate directions, to: KeyExchangeExceptions

  @doc "The settings an exception can have."
  @spec exception_settings() :: [String.t()]
  defdelegate exception_settings, to: KeyExchangeExceptions, as: :settings

  @doc """
  The effective mode of a leg to or from `host` for a tenant. A leg with no
  tenant is `:prefer`.
  """
  @spec mode(String.t() | nil, direction(), String.t() | nil) :: mode()
  def mode(nil, _direction, _host), do: :prefer

  def mode(tenant_id, direction, host) when is_binary(tenant_id) do
    tenant_id
    |> Alternera.Settings.get_settings()
    |> mode_for(direction, host)
  end

  @doc """
  The effective mode from a tenant's settings map (the settings cache's
  keys): an exception for the host, else the direction's setting.
  """
  @spec mode_for(map() | nil, direction(), String.t() | nil) :: mode()
  def mode_for(settings, direction, host) when is_map(settings) do
    case exception_mode(settings, direction, host) do
      nil -> direction_mode(settings, direction)
      mode -> mode
    end
  end

  def mode_for(_settings, _direction, _host), do: :prefer

  @doc """
  The effective client mode of a TLS handshake with a reverse site's
  client, for `host` (the SNI): an exception for the host, else the site's
  own setting (`site`, the site cache entry or the site, with
  `key_exchange_client` and `key_exchange_client_report_only`), else the
  tenant's client setting. A site whose `key_exchange_client` is nil
  follows the tenant.
  """
  @spec site_mode(String.t() | nil, map(), String.t() | nil) :: mode()
  def site_mode(nil, _site, _host), do: :prefer

  def site_mode(tenant_id, site, host) when is_binary(tenant_id) do
    tenant_id
    |> Alternera.Settings.get_settings()
    |> site_mode_for(site, host)
  end

  @doc "`site_mode/3` from a tenant's settings map (the settings cache's keys)."
  @spec site_mode_for(map() | nil, map(), String.t() | nil) :: mode()
  def site_mode_for(settings, site, host) do
    case site_setting(site) do
      nil ->
        mode_for(settings, :client, host)

      {setting, report_only} ->
        exception = if is_map(settings), do: exception_mode(settings, :client, host)
        exception || setting_mode(setting, report_only)
    end
  end

  @doc """
  A site's own client setting as `{setting, report_only}`, or nil when the
  site follows the tenant.
  """
  @spec site_setting(map()) :: {:prefer | :require, boolean()} | nil
  def site_setting(%{key_exchange_client: setting} = site) when setting in [:prefer, :require],
    do: {setting, Map.get(site, :key_exchange_client_report_only, true) != false}

  def site_setting(_site), do: nil

  defp exception_mode(settings, direction, host) do
    case exception_for(Map.get(settings, :key_exchange_exceptions, []), direction, host) do
      nil -> nil
      exception -> exception_setting_mode(exception)
    end
  end

  @doc "The mode an exception sets for the hosts it matches."
  @spec exception_setting_mode(map()) :: mode()
  def exception_setting_mode(%{"setting" => "allow_classical"}), do: :prefer
  def exception_setting_mode(%{"setting" => "classical_only"}), do: :classical_only
  def exception_setting_mode(%{"setting" => "require"}), do: :require

  defp direction_mode(settings, :upstream),
    do:
      setting_mode(
        Map.get(settings, :key_exchange_upstream, :prefer),
        Map.get(settings, :key_exchange_upstream_report_only, true)
      )

  defp direction_mode(settings, :client),
    do:
      setting_mode(
        Map.get(settings, :key_exchange_client, :prefer),
        Map.get(settings, :key_exchange_client_report_only, true)
      )

  defp setting_mode(:require, false), do: :require
  defp setting_mode(:require, _report_only), do: :report
  defp setting_mode(_prefer, _report_only), do: :prefer

  @doc """
  The exception that applies to `host` in `direction`, or `nil`. An exact
  pattern wins over a wildcard; among wildcards the longest wins.
  """
  @spec exception_for([map()] | nil, direction(), String.t() | nil) :: map() | nil
  def exception_for(exceptions, direction, host)
      when is_list(exceptions) and is_binary(host) and host != "" do
    dir = Atom.to_string(direction)
    # A fully qualified name (`example.com.`) is the same host: an SNI or a
    # Host header may carry the root's dot, a pattern never does.
    host = host |> String.downcase() |> String.trim_trailing(".")

    exceptions
    |> Enum.filter(fn exception ->
      exception["direction"] == dir and is_binary(exception["pattern"]) and
        HostnameMatcher.matches_pattern?(host, exception["pattern"])
    end)
    |> Enum.max_by(&specificity/1, fn -> nil end)
  end

  def exception_for(_exceptions, _direction, _host), do: nil

  defp specificity(%{"pattern" => "*." <> _ = pattern}), do: {0, byte_size(pattern)}
  defp specificity(%{"pattern" => pattern}), do: {1, byte_size(pattern)}

  @doc """
  The `:ssl` options a tenant's policy adds to a dial to `host`: the
  upstream mode for the host and the tenant's minimum TLS version, through
  `upstream_ssl_options/2`. `[]` for a tenant whose settings are not cached.
  """
  @spec upstream_options(String.t(), String.t()) :: keyword()
  def upstream_options(tenant_id, host) when is_binary(tenant_id) and is_binary(host) do
    settings = Alternera.Settings.get_settings(tenant_id)

    if is_map(settings) do
      upstream_ssl_options(
        mode_for(settings, :upstream, host),
        Map.get(settings, :minimum_tls_version, :tls12)
      )
    else
      []
    end
  end

  @doc """
  The minimum TLS version of a tenant, `:tls12` when it has none cached.
  """
  @spec minimum_tls(String.t() | nil) :: :tls12 | :tls13
  def minimum_tls(nil), do: :tls12

  def minimum_tls(tenant_id) do
    case Alternera.Settings.get_settings(tenant_id) do
      %{minimum_tls_version: :tls13} -> :tls13
      _ -> :tls12
    end
  end

  @doc """
  `base` with every option `opts` also sets taken out, then `opts`: `:ssl`
  reads the first of two options with the same key, so an option added
  after a dialer's base would otherwise lose to it.
  """
  @spec over_base(list(), keyword()) :: list()
  def over_base(base, opts) do
    keys = for {key, _} <- opts, do: key

    merged =
      Enum.reject(base, fn
        {key, _} -> key in keys
        _flag -> false
      end) ++ opts

    if tls13_only?(merged), do: drop_tls12_only(merged), else: merged
  end

  # Options `:ssl` refuses beside `versions: [:"tlsv1.3"]`
  # (`{:options, :incompatible, …}`): they belong to TLS 1.2 and older, and a
  # dialer's or listener's base carries some (`reuse_sessions`,
  # `secure_renegotiate`).
  @tls12_only [
    :reuse_sessions,
    :reuse_session,
    :secure_renegotiate,
    :client_renegotiation,
    :fallback,
    :beast_mitigation,
    :padding_check,
    :psk_identity,
    :srp_identity,
    :user_lookup_fun,
    :dh,
    :dhfile
  ]

  @doc """
  `opts` without the options `:ssl` accepts only with TLS 1.2 or older, for
  a list whose `versions` is TLS 1.3 alone.
  """
  @spec drop_tls12_only(list()) :: list()
  def drop_tls12_only(opts) do
    Enum.reject(opts, fn
      {key, _} -> key in @tls12_only
      _flag -> false
    end)
  end

  @doc """
  The `:ssl` options a mode and the tenant's minimum TLS version add to a
  dial: `versions` and, where the mode narrows them, `supported_groups`.
  `:prefer` and `:report` keep OTP's default groups.
  """
  @spec upstream_ssl_options(mode(), :tls12 | :tls13) :: keyword()
  def upstream_ssl_options(mode, minimum_tls), do: ssl_options(mode, minimum_tls)

  @doc """
  The options a server-side handshake toward a client takes for a mode:
  the same narrowing as a dial, so a Require leg finds no group in common
  with a client that offers no hybrid, and the handshake fails.
  """
  @spec server_ssl_options(mode(), :tls12 | :tls13) :: keyword()
  def server_ssl_options(mode, minimum_tls), do: ssl_options(mode, minimum_tls)

  # On a runtime without the ML-KEM groups (OTP before 28, or an OpenSSL
  # without them) the list is empty: `:ssl` then refuses the options
  # (`{:options, {:supported_groups, :none_valid}}`), so the leg fails closed
  # rather than falling back to a classical group, and
  # `explain_dial_error/2` names why.
  defp ssl_options(:require, _minimum_tls) do
    groups = hybrid_groups()
    if groups == [], do: warn_no_hybrid_groups()
    [versions: [:"tlsv1.3"], supported_groups: groups]
  end

  defp ssl_options(:classical_only, minimum_tls),
    do: [versions: versions(minimum_tls), supported_groups: classical_groups()]

  defp ssl_options(_prefer_or_report, :tls13), do: [versions: [:"tlsv1.3"]]
  defp ssl_options(_prefer_or_report, _minimum_tls), do: []

  defp versions(:tls13), do: [:"tlsv1.3"]
  defp versions(_tls12), do: [:"tlsv1.3", :"tlsv1.2"]

  @doc """
  The hybrid groups this OTP offers, best first; `available` is for tests.
  Empty on a runtime without ML-KEM.
  """
  @spec hybrid_groups([atom()]) :: [atom()]
  def hybrid_groups(available \\ :ssl.groups()),
    do: Enum.filter(@hybrid_groups, &(&1 in available))

  # Once per node: every Require leg fails until the runtime changes, and a
  # log line per dial would drown the rest.
  defp warn_no_hybrid_groups do
    unless :persistent_term.get({__MODULE__, :no_hybrid_warned}, false) do
      :persistent_term.put({__MODULE__, :no_hybrid_warned}, true)

      Logger.error(
        "Key exchange policy: this runtime offers no post-quantum group " <>
          "(#{Enum.join(@hybrid_groups, ", ")}); every connection under Require is refused"
      )
    end

    :ok
  end

  @doc "OTP's default groups with every post-quantum one taken out."
  @spec classical_groups() :: [atom()]
  def classical_groups, do: Enum.reject(:ssl.groups(:default), &KeyExchange.post_quantum?/1)

  @doc """
  A dial's TLS error, named for the policy when the policy caused it: the
  dial offered only the hybrid groups (Require) or only TLS 1.3 (the
  minimum version), and the server answered with the alert a server sends
  when it shares no group (`insufficient_security`, or a `handshake_failure`
  it sent) or no version (`protocol_version`). Then `{:key_exchange_refused, alert}` or
  `{:tls_version_refused, alert}`. A Require dial on a runtime without the
  ML-KEM groups, refused by `:ssl` before a byte was sent, is
  `{:key_exchange_refused, :no_post_quantum_group}`. Any other error is
  returned as it is.
  """
  @spec explain_dial_error(term(), list()) :: term()
  def explain_dial_error({:tls_alert, {:insufficient_security, _}} = alert, opts) do
    if hybrid_only?(opts), do: {:key_exchange_refused, alert}, else: alert
  end

  # Many servers answer a hello whose groups they share none of with a plain
  # handshake failure. Only one the server sent counts: an alert this side
  # generated is about the server's certificate or parameters.
  def explain_dial_error({:tls_alert, {:handshake_failure, message}} = alert, opts) do
    if hybrid_only?(opts) and received?(message),
      do: {:key_exchange_refused, alert},
      else: alert
  end

  def explain_dial_error({:tls_alert, {:protocol_version, _}} = alert, opts) do
    cond do
      hybrid_only?(opts) -> {:key_exchange_refused, alert}
      tls13_only?(opts) -> {:tls_version_refused, alert}
      true -> alert
    end
  end

  # Require on a runtime without ML-KEM: `:ssl` refused the empty group
  # list before a byte was sent (see `ssl_options/2`). The dialers scrub
  # the error first (`CertificateVerifier.scrub_connect_error/1` redacts an
  # option's value), so only the key is matched.
  def explain_dial_error({:options, {:supported_groups, _}} = reason, opts) do
    if List.keyfind(opts, :supported_groups, 0) == {:supported_groups, []},
      do: {:key_exchange_refused, :no_post_quantum_group},
      else: reason
  end

  def explain_dial_error(reason, _opts), do: reason

  defp hybrid_only?(opts) do
    case List.keyfind(opts, :supported_groups, 0) do
      {:supported_groups, [_ | _] = groups} -> Enum.all?(groups, &KeyExchange.post_quantum?/1)
      _ -> false
    end
  end

  defp tls13_only?(opts), do: List.keyfind(opts, :versions, 0) == {:versions, [:"tlsv1.3"]}

  defp received?(message), do: message |> to_string() |> String.contains?("received SERVER ALERT")

  @doc """
  Whether a connection that went through would have been refused under
  Require: the mode is `:report` and the connection is not post-quantum.
  A connection whose kind is unknown (`nil`, no TLS or nothing recorded) is
  never marked.
  """
  @spec would_refuse?(mode(), :post_quantum | :classical | :tls12 | nil) :: boolean()
  def would_refuse?(:report, kind) when kind in [:classical, :tls12], do: true
  def would_refuse?(_mode, _kind), do: false

  @doc """
  Whether a client's hello, under a mode, is refused before the handshake
  goes on: `:require` and an offer with no post-quantum group. An offer the
  listener could not read (`nil`) is not refused here; the narrowed groups
  refuse it in the handshake instead.
  """
  @spec refuse_client_hello?(mode(), boolean() | nil) :: boolean()
  def refuse_client_hello?(:require, false), do: true
  def refuse_client_hello?(_mode, _offered_post_quantum), do: false

  @doc "Validates a list of exceptions: see `Alternera.Accounts.KeyExchangeExceptions.validate/1`."
  @spec validate_exceptions([map()]) :: {:ok, [map()]} | {:error, String.t()}
  defdelegate validate_exceptions(exceptions), to: KeyExchangeExceptions, as: :validate
end
