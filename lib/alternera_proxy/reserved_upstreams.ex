defmodule AlterneraProxy.ReservedUpstreams do
  @moduledoc """
  The host suffixes installed plugins claim (`AlterneraProxy.Plugin.Provisional.Upstream`),
  and the answers for a name under one of them: whose it is, where a call of
  the owner dials it, and with which TLS options.

  `AlterneraProxy.Application` installs the claims from the plugin registry at
  boot, before any listener starts; the table is a `:persistent_term` read on
  every dial, rewritten only by `install/1`. Before an install (a unit test
  that starts nothing) no name is claimed.

  The SSRF guard refuses every claimed name (`SsrfProtection`). Only a dial
  marked `:reserved`, which `H1PoolForwarder` makes for a plugin's own call
  while its target is still the name the call addressed and the name is still
  that plugin's, asks `dial/2` here. `SSL.CertificateVerifier` asks `tls/1`
  for a claimed name in place of the tenant's settings.
  """

  require Logger

  alias AlterneraProxy.Plugin.Provisional.Upstream
  alias AlterneraProxy.SsrfProtection

  @key {__MODULE__, :claims}

  @typedoc "A claim: the suffix, the plugin module and the plugin's id."
  @type claim :: %{suffix: String.t(), module: module(), id: String.t()}

  @doc """
  Installs the claims of `plugins`, the ones exporting `upstream_suffix/0`.
  Raises on a suffix `Upstream.valid_suffix?/1` refuses, and on two claims
  where one suffix ends with the other: a name would have two owners.
  """
  @spec install([module()]) :: :ok
  def install(plugins) when is_list(plugins) do
    claims = plugins |> Enum.filter(&claims?/1) |> Enum.map(&claim!/1)
    check_overlaps!(claims)
    :persistent_term.put(@key, claims)
    :ok
  end

  @doc "The installed claims."
  @spec claims() :: [claim()]
  def claims, do: :persistent_term.get(@key, [])

  @doc "The claim `host` falls under, or `:none`."
  @spec owner(String.t()) :: {:ok, claim()} | :none
  def owner(host) when is_binary(host) do
    name = Upstream.normalize(host)

    case Enum.find(claims(), &under?(name, &1.suffix)) do
      nil -> :none
      claim -> {:ok, claim}
    end
  end

  def owner(_host), do: :none

  @doc """
  `host` as a claim is compared against: lower-cased, without a trailing dot
  (`Upstream.normalize/1`). The proxy asks here rather than the SDK, which it
  calls only through the hooks.
  """
  @spec normalize(String.t()) :: String.t()
  defdelegate normalize(host), to: Upstream

  @doc "Whether `host` is a claimed name."
  @spec reserved?(String.t()) :: boolean()
  def reserved?(host), do: owner(host) != :none

  @doc """
  The addresses a call of the owner dials `host` at on `port`: the owner's
  `dial/2`, checked for shape. `:not_reserved` for a name nobody claims.
  """
  @spec dial(String.t(), :inet.port_number() | String.t()) ::
          {:ok, [:inet.ip_address(), ...]} | {:error, atom()} | :not_reserved
  def dial(host, port) do
    with {:ok, claim} <- owner(host),
         {:ok, port} <- SsrfProtection.port_number(port) do
      case call(claim, :dial, [Upstream.normalize(host), port]) do
        {:ok, [_ | _] = targets} = ok ->
          if Enum.all?(targets, &ip_address?/1), do: ok, else: malformed(claim, :dial, ok)

        {:error, reason} = error when is_atom(reason) ->
          error

        other ->
          malformed(claim, :dial, other)
      end
    else
      :none -> :not_reserved
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The TLS options for a dial to `host`: the owner's `tls/1`, `{:error,
  :no_tls}` when it exports none, `:not_reserved` for a name nobody claims.
  """
  @spec tls(String.t()) :: {:ok, keyword()} | {:error, atom()} | :not_reserved
  def tls(host) do
    case owner(host) do
      :none ->
        :not_reserved

      {:ok, claim} ->
        if function_exported?(claim.module, :tls, 1) do
          case call(claim, :tls, [Upstream.normalize(host)]) do
            {:ok, opts} = ok when is_list(opts) -> ok
            {:error, reason} = error when is_atom(reason) -> error
            other -> malformed(claim, :tls, other)
          end
        else
          {:error, :no_tls}
        end
    end
  end

  defp claims?(plugin) do
    Code.ensure_loaded?(plugin) and function_exported?(plugin, :upstream_suffix, 0)
  end

  defp claim!(plugin) do
    suffix = plugin.upstream_suffix()

    unless Upstream.valid_suffix?(suffix) do
      raise ArgumentError,
            "#{inspect(plugin)} claims the host suffix #{inspect(suffix)}: a suffix starts " <>
              "with a dot and ends with .internal, in lower case (`Plugin.Provisional.Upstream`)"
    end

    unless function_exported?(plugin, :dial, 2) do
      raise ArgumentError, "#{inspect(plugin)} claims #{suffix} but exports no dial/2"
    end

    %{suffix: suffix, module: plugin, id: plugin.__plugin__().id}
  end

  defp check_overlaps!(claims) do
    for a <- claims, b <- claims, a.module != b.module, under?(a.suffix, b.suffix) do
      raise ArgumentError,
            "#{inspect(a.module)} claims #{a.suffix} and #{inspect(b.module)} claims " <>
              "#{b.suffix}: a name under both would have two owners"
    end

    :ok
  end

  # `name` is the suffix's own name without its dot, or a name under it.
  defp under?(name, "." <> bare = suffix), do: name == bare or String.ends_with?(name, suffix)

  defp ip_address?(address), do: :inet.is_ip_address(address)

  # A plugin's callback runs in the dialing process: a raise, throw or exit
  # there would take the client's connection with it, so it is logged and
  # fails the call.
  defp call(claim, function, args) do
    apply(claim.module, function, args)
  catch
    kind, reason ->
      Logger.error(
        "[ReservedUpstreams] #{inspect(claim.module)}.#{function} failed: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      {:error, :plugin_failed}
  end

  defp malformed(claim, function, answer) do
    Logger.error(
      "[ReservedUpstreams] #{inspect(claim.module)}.#{function} answered #{shape(answer)}, " <>
        "not what `Plugin.Provisional.Upstream` asks for"
    )

    {:error, :plugin_failed}
  end

  # The answer's shape, never its content: a `tls/1` answer may hold key
  # material.
  defp shape({tag, value}) when is_atom(tag), do: "{#{inspect(tag)}, #{type_of(value)}}"
  defp shape(answer), do: type_of(answer)

  defp type_of(value) when is_list(value) do
    if Enum.all?(value, &ip_address?/1), do: "a list", else: "a list holding a non-address"
  end

  defp type_of(value) when is_atom(value), do: inspect(value)
  defp type_of(value) when is_tuple(value), do: "a tuple of #{tuple_size(value)}"
  defp type_of(value) when is_map(value), do: "a map"
  defp type_of(value) when is_binary(value), do: "a binary"
  defp type_of(_value), do: "another term"
end
