defmodule Alternera.Proxy.AuthRenewal do
  alias Alternera.HeaderUtils
  alias Alternera.LogSafe
  alias Alternera.Proxy.Interceptors.TestHook

  @moduledoc """
  Renews an Authorize step's token when the upstream answers `401`, as an
  OAuth client refreshes on a 401: every door asks this module whether a
  response head it has not yet passed on is one to renew for, renews the
  token, and sends the request once more with it.

  `Plugins.Authorize` leaves the directive `authorization_renewal` on the
  exchange (`directive/2`): the URL the profile was chosen for (scheme,
  host and port only) and a SHA-256 of the `Authorization` value it wrote.
  The directive is in-flight state, never recorded; it holds no token.

  A response is renewed for (`renewable/3`) when it is a `401`, the
  directive is there, and the request still carries the value the step
  wrote: a later step that replaced the header made it its own, and its
  401 is passed on. `renew/4` picks the profile for the URL again
  (`Testing.AuthHostMatcher.match_url/2`) and calls
  `Testing.AuthTokenCache.authorize/5` with `renew:` the rejected value,
  which drops the cached token only while it is still that one, so
  concurrent renewals share one fetch.

  A door renews once per exchange and only a request it can send again
  unchanged: one without a body, or with its body held whole. What the
  client gets when the token cannot be renewed is the upstream's 401.
  Every door holds at most `hold_bytes/0` of the 401 and keeps at most
  `body_bytes/0` of a request body it may send again, both in memory.

  The outcome is reported once (`[:alternera, :auth, :renewal]`
  with `outcome`, and a log line): `renew/4` reports a renewal that got
  no token, the door reports `resent/2` when the request went out again
  with the new one, or `not_resent/3` when it could not. A 401 to a
  request the door could not send again (its body streamed on, passed
  `body_bytes/0`, or ended with trailers) is not renewed for at all: the
  door reports it with `unrenewable/3` (outcome `:unrenewable`) and
  records the fact `auth_renewal: :unrenewable`, so the exchange says
  why the client got the 401.
  """

  require Logger

  @directive :authorization_renewal
  @hold_bytes 64 * 1024
  @body_bytes 1024 * 1024

  @doc "The most of a 401's body a door holds while it renews the token."
  @spec hold_bytes() :: pos_integer()
  def hold_bytes, do: @hold_bytes

  @doc "The most of a request body a door keeps to send again."
  @spec body_bytes() :: pos_integer()
  def body_bytes, do: @body_bytes

  @typedoc "What `directive/2` leaves on the exchange."
  @type entry :: %{url: String.t(), value_hash: binary()}

  @doc "The directive key."
  @spec key() :: atom()
  def key, do: @directive

  @doc """
  The directive for a token written as `value`, with the profile chosen for
  `url`: only its scheme, host and port are kept, since a query may hold a
  secret and the profile is chosen without it.
  """
  @spec directive(String.t() | nil, String.t()) :: %{optional(atom()) => entry()}
  def directive(url, value) when is_binary(value) do
    case origin(url) do
      nil -> %{}
      origin -> %{@directive => %{url: origin, value_hash: hash(value)}}
    end
  end

  @doc """
  `{:ok, entry, rejected}` when `status` is a `401` to a request whose
  `Authorization` (in `headers`, a map or a tuple list) is still the value
  an Authorize step wrote; `:none` otherwise.
  """
  @spec renewable(map() | nil, map() | [{String.t(), String.t()}], integer()) ::
          {:ok, entry(), String.t()} | :none
  def renewable(directives, headers, 401) when is_map(directives) do
    with %{url: _, value_hash: value_hash} = entry <- Map.get(directives, @directive),
         value when is_binary(value) <- authorization(headers),
         true <- same_hash?(hash(value), value_hash) do
      {:ok, entry, value}
    else
      _ -> :none
    end
  end

  def renewable(_directives, _headers, _status), do: :none

  @doc """
  The directive's entry when a `401` to the request with `headers` would
  be renewed for (`renewable/3`), else nil: what a door hands the process
  that reads the response.
  """
  @spec entry(map() | nil, map() | [{String.t(), String.t()}]) :: entry() | nil
  def entry(directives, headers) do
    case renewable(directives, headers, 401) do
      {:ok, entry, _rejected} -> entry
      :none -> nil
    end
  end

  @doc """
  `headers` with a new token for the rejected one, and the directive for
  it (so a later door, or the recording, compares against the new value);
  `{:error, detail}` when no profile applies to the URL any more or no
  token can be fetched. `opts`: `:trace_id`, the trace the fetch joins.
  """
  @spec renew(String.t() | nil, entry(), map() | [{String.t(), String.t()}], keyword()) ::
          {:ok, map() | [{String.t(), String.t()}], %{optional(atom()) => entry()}}
          | {:error, String.t()}
  def renew(nil, _entry, _headers, _opts), do: {:error, "the request belongs to no tenant"}

  def renew(tenant_id, %{url: url}, headers, opts) do
    case TestHook.match_auth_profile(tenant_id, url) do
      {:ok, profile} ->
        tenant_id
        |> fetch_new(profile, headers, url, opts)
        |> report(tenant_id, url)

      :nomatch ->
        report({:error, "no enabled auth profile applies to #{url} any more"}, tenant_id, url)
    end
  end

  defp fetch_new(tenant_id, profile, headers, url, opts) do
    case TestHook.authorize(headers, tenant_id, profile, nil,
           renew: authorization(headers),
           trace_id: Keyword.get(opts, :trace_id)
         ) do
      {:ok, headers} ->
        renewed(headers, url, profile)

      # Refused as too soon after the token's fetch: logged once per token
      # by `AuthTokenCache`, so counted here and not said again for every
      # request a client answered 401 sends.
      {:error, {:recent, detail}} ->
        {:recent, "no token from auth profile #{inspect(profile.name)}: #{detail}"}

      {:error, detail} ->
        {:error, "no token from auth profile #{inspect(profile.name)}: #{detail}"}
    end
  end

  defp report({:ok, _headers, _directive} = result, _tenant_id, _url), do: result

  defp report({:recent, detail}, tenant_id, _url) do
    emit(tenant_id, :failed)
    {:error, detail}
  end

  defp report({:error, detail} = result, tenant_id, url) do
    not_resent(
      tenant_id,
      %{url: url},
      "the token was not renewed (#{detail}); the client gets the 401"
    )

    result
  end

  # The value goes into a raw HTTP/1.1 head (`replace_in_block/2`): a token
  # endpoint that answered with a line break or a NUL in its token would
  # inject a header, so such a token is refused. The fetcher's error
  # details never hold token material (`Testing.AuthTokenFetcher`).
  defp renewed(headers, url, profile) do
    case authorization(headers) do
      value when is_binary(value) ->
        if String.contains?(value, ["\r", "\n", <<0>>]),
          do:
            {:error,
             "the token from auth profile #{inspect(profile.name)} holds a line break or a NUL"},
          else: {:ok, headers, directive(url, value)}

      nil ->
        {:error, "auth profile #{inspect(profile.name)} wrote no Authorization header"}
    end
  end

  @doc "The request went out again with the renewed token."
  @spec resent(String.t() | nil, entry() | %{url: String.t()}) :: :ok
  def resent(tenant_id, %{url: url}) do
    Logger.info(
      "[AuthRenewal] #{LogSafe.url(url)} answered 401: renewed the token, sent once more"
    )

    emit(tenant_id, :renewed)
  end

  @doc """
  The request did not go out again: `reason` says why and what the client
  gets, and names no credential.
  """
  @spec not_resent(String.t() | nil, entry() | %{url: String.t()}, String.t()) :: :ok
  def not_resent(tenant_id, %{url: url}, reason) do
    Logger.warning("[AuthRenewal] #{LogSafe.url(url)} answered 401 and #{reason}")
    emit(tenant_id, :failed)
  end

  @doc """
  A 401 to an Authorize step's token, to a request the door cannot send
  again, so it renewed nothing: `reason` says why, and names no
  credential. The client gets the 401.
  """
  @spec unrenewable(String.t() | nil, entry() | %{url: String.t()}, String.t()) :: :ok
  def unrenewable(tenant_id, %{url: url}, reason) do
    Logger.warning(
      "[AuthRenewal] #{LogSafe.url(url)} answered 401 to the Authorize step's token and the request " <>
        "cannot be sent again (#{reason}); the token was not renewed, the client gets the 401"
    )

    emit(tenant_id, :unrenewable)
  end

  defp emit(tenant_id, outcome) do
    :telemetry.execute([:alternera, :auth, :renewal], %{count: 1}, %{
      tenant_id: tenant_id,
      outcome: outcome
    })
  end

  @doc """
  An H1 header block (`"Name: value\\r\\n…\\r\\n"`) with the value of its
  first `Authorization` line replaced by `value`, the line's name kept as
  it was, and any further `Authorization` lines dropped, as
  `Testing.AuthHeaderWriter` drops them from a header list: a stale
  credential never rides along beside the new one. An obs-fold
  continuation of a replaced or dropped line (a line starting with a space
  or a tab) goes with it; the head grammar refuses folds at both doors, so
  this is a guard. `:not_found` when it has none.
  """
  @spec replace_in_block(binary(), String.t()) :: {:ok, binary()} | :not_found
  def replace_in_block(headers_block, value) do
    {lines, tail} =
      headers_block
      |> :binary.split("\r\n", [:global])
      |> Enum.split_while(&(&1 != ""))

    {kept, replaced?, _in_authorization?} =
      Enum.reduce(lines, {[], false, false}, fn line, {kept, replaced?, in_auth?} ->
        cond do
          in_auth? and continuation?(line) -> {kept, replaced?, true}
          name = authorization_line_name(line) -> authorization_line(kept, replaced?, name, value)
          true -> {[line | kept], replaced?, false}
        end
      end)

    if replaced?,
      do: {:ok, Enum.join(Enum.reverse(kept) ++ tail, "\r\n")},
      else: :not_found
  end

  defp authorization_line(kept, false, name, value),
    do: {[name <> ": " <> value | kept], true, true}

  defp authorization_line(kept, true, _name, _value), do: {kept, true, true}

  defp continuation?(<<c, _::binary>>) when c in [?\s, ?\t], do: true
  defp continuation?(_line), do: false

  defp authorization_line_name(line) do
    case :binary.split(line, ":") do
      [name, _value] -> if HeaderUtils.lower?(String.trim(name), "authorization"), do: name
      _other -> nil
    end
  end

  @doc "The `Authorization` value in `headers` (a map or a tuple list), any case."
  @spec authorization(map() | [{String.t(), String.t()}]) :: String.t() | nil
  def authorization(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if HeaderUtils.lower?(to_string(name), "authorization"), do: to_string(value)
    end)
  end

  defp hash(value), do: :crypto.hash(:sha256, value)

  # Constant time, though both sides are hashes the proxy made.
  defp same_hash?(a, b) when is_binary(b) and byte_size(a) == byte_size(b),
    do: :crypto.hash_equals(a, b)

  defp same_hash?(_a, _b), do: false

  defp origin(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when is_binary(scheme) and is_binary(host) and host != "" and is_integer(port) ->
        host = if String.contains?(host, ":"), do: "[#{host}]", else: host
        "#{scheme}://#{host}:#{port}/"

      _other ->
        nil
    end
  end

  defp origin(_url), do: nil
end
