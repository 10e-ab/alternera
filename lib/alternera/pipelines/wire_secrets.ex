defmodule Alternera.Pipelines.WireSecrets do
  @moduledoc """
  Resolves secret references where bytes leave the proxy.

  A pipeline step never resolves `{{secret.NAME}}`. Where a step's setting
  holds one, the step writes it stamped with its exchange's token
  (`stamp/2`, from `Pipelines.TenantVars.value/4`):
  `{{secret.NAME.TOKEN}}`, `TOKEN` 22 base64url characters, 16 random
  bytes minted when the exchange's request head was read (`new_token/0`).
  The stamped reference travels through the steps as text and is replaced
  by the value only at the last moment, by the code that writes the
  request to a socket: the H1 pool's head send and the H1→H2 bridge, the
  H2 holder's stream open and the H2→H1 translator, the WebSocket
  upgrade's request, a request body `Streaming.BodyRewrite` re-encodes,
  and the preview's "call upstream now" (`Pipelines.PreviewUpstream`). A
  Request step sends its call stamped over the loopback
  (`Proxy.ForwardCall`); the child exchange takes the parent's token as
  its own and resolves at its own upstream write.

  Only a reference stamped with the token of the exchange being sent is
  replaced. A plain `{{secret.NAME}}`, one stamped with another token, a
  plain variable and a name the tenant does not define all go out as
  text. A client never knows the token: it is minted after the client's
  head is read and dies with the exchange. So a client that writes a
  secret reference into its own request, to an upstream it chose, gets
  the text it wrote sent there, never the value.

  Nothing the proxy keeps or shows holds the token: the recorder (the
  request, and the response's headers through `unstamp_response/1`), the
  pending row, the pipeline executions, the step outputs, the preview and
  the request a mock or test is matched against all take the text
  through `unstamp/1` or `unstamp_term/1`, which leaves `{{secret.NAME}}`.
  A place that missed it would show a dead token, never a value.

  Nothing searches an exchange that holds no stamp. The exchange says
  which of its parts a step left one in (`Proxy.ExchangeMetadata`'s
  `secrets`, set by `Pipelines.Runner` from `Pipelines.SecretParts`, no
  text searched): the recorder's prepared request carries it as
  `metadata` (`unstamp_exchange/2`), a door's test request as `:secrets`
  (`unstamp_request/1`), and one that names no part comes back as it
  was. One that names a part is searched whole, since a step that copies
  a value can carry a stamp into a part no step wrote a secret to. A map
  that does not say is searched.

  Nothing the proxy sends the client holds it either. A response is never
  resolved; what a step writes toward the client is unstamped where it
  leaves the steps: an answer (Respond, a Script's, On error's) and a held
  response body in `Pipelines.Runner`, the pieces a streamed response step
  writes before and after the body in its filter, and the response header
  values a step wrote in `Streaming.ResponsePipelineTransforms`. Every
  door serves those, so the client gets `{{secret.NAME}}` as the setting
  writes it.

  Where a reference sits decides the form it takes and the value it is
  replaced with:

    * a header value (`resolve_header_value/3`, `resolve_headers/3`, the
      block of `resolve_head/4`): the reference as written; a value with
      a CR, LF or NUL is refused, since it would end the line or the
      head (`Bridge.HeaderTranslator.forbidden_octet?/1`);
    * a request target or URL (`resolve_target/3`, `resolve_url/3`, the
      line of `resolve_head/4`, `:path` in `resolve_headers/3`): the
      reference as written or percent-encoded
      (`%7B%7Bsecret.NAME.TOKEN%7D%7D`, as a step's query or path builder
      encodes it); the value is percent-encoded, unreserved characters
      kept, so it stays one path segment or one query value;
    * a body (`resolve_body/3`): the reference as written, the value as
      it is.

  A secret that cannot be decrypted is an error, as is a value a header
  cannot carry: the caller fails the request (a 502 at a door, a failed
  call in a step); a header is never dropped silently, since a request
  sent without its credential is worse than one not sent.

  The tenant's variables are read once per call that finds a reference
  (`TenantVars.scope/2`, an ETS read); a request without `{{secret.`
  costs one `:binary.match/2` per text.
  """

  alias Alternera.Pipelines.TenantVars
  alias Alternera.Proxy.ExchangeMetadata

  @token_bytes 16

  # A token is 22 base64url characters (`new_token/0`); the four patterns
  # spell it out, since a sigil in an attribute takes no interpolation.
  @raw ~r/\{\{secret\.([A-Z0-9_]+)\.([A-Za-z0-9_-]{22})\}\}/
  # Only the hex digits of the escapes take either case: `secret`, the
  # name and the token are matched as `@raw` matches them, and the four
  # marks below are exactly the prefixes this pattern can start with.
  @encoded ~r/%7[Bb]%7[Bb]secret\.([A-Z0-9_]+)\.([A-Za-z0-9_-]{22})%7[Dd]%7[Dd]/
  @raw_stamp ~r/(\{\{secret\.[A-Z0-9_]+)\.[A-Za-z0-9_-]{22}(\}\})/
  @encoded_stamp ~r/(%7[Bb]%7[Bb]secret\.[A-Z0-9_]+)\.[A-Za-z0-9_-]{22}(%7[Dd]%7[Dd])/
  @raw_mark "{{secret."
  @encoded_marks ["%7B%7Bsecret.", "%7b%7bsecret.", "%7B%7bsecret.", "%7b%7Bsecret."]
  @marks [@raw_mark | @encoded_marks]
  # `:binary.match/2` given the list builds its search structure on every
  # call, about 7 µs, against 0.3 µs for the pattern compiled once; every
  # string of every request a test is matched against and of every exchange
  # recorded goes through it. A compiled pattern is a reference, which an
  # attribute cannot hold, so it is kept in `:persistent_term`, under a key
  # that names the marks: a reloaded module with other marks compiles its
  # own instead of using a stale one.
  @marks_key {__MODULE__, :marks, :erlang.phash2(@marks)}
  @raw_mark_key {__MODULE__, :raw_mark, :erlang.phash2(@raw_mark)}

  @type token :: String.t() | nil
  @type scope :: TenantVars.scope() | nil
  @type pairs :: [{String.t(), String.t()}]

  @doc "A fresh exchange token: 16 random bytes, base64url without padding."
  @spec new_token() :: String.t()
  def new_token,
    do: @token_bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  @doc """
  The reference a step writes for the secret `name` in an exchange whose
  token is `token`; `{{secret.NAME}}`, which nothing resolves, without one.
  """
  @spec stamp(String.t(), token()) :: String.t()
  def stamp(name, nil), do: "{{secret.#{name}}}"
  def stamp(name, token) when is_binary(token), do: "{{secret.#{name}.#{token}}}"

  @doc """
  `text` with every stamped reference, as written or percent-encoded, put
  back to the reference the step's setting holds: what the proxy keeps
  and shows in place of the text it sends.
  """
  @spec unstamp(binary()) :: binary()
  def unstamp(text) when is_binary(text) do
    if :binary.match(text, marks()) == :nomatch do
      text
    else
      text
      |> then(&Regex.replace(@raw_stamp, &1, "\\1\\2"))
      |> then(&Regex.replace(@encoded_stamp, &1, "\\1\\2"))
    end
  end

  @doc """
  `unstamp/1` over every binary in `term` (maps, structs, lists, tuples).
  A term without a secret reference in it comes back as it is, untouched:
  finding that out allocates nothing.
  """
  @spec unstamp_term(term()) :: term()
  def unstamp_term(term), do: if(marked?(term), do: unstamp_in(term), else: term)

  @request_fields [:url, :path, :query_string, :query_params, :headers, :body]

  @doc """
  A request map (a door's pipeline request) with the fields a step writes
  unstamped (`unstamp_term/1`): the URL, path, query and headers, and the
  body. What a mock or test is matched against, so a condition holding
  `{{secret.NAME}}` compares with what the step's setting wrote.

  A door's request says which parts of its exchange a step left a stamped
  reference in (`:secrets`, `Proxy.ExchangeMetadata`): one that says none
  comes back as it is, without a search. One that does not say (a request
  built elsewhere) is searched.
  """
  @spec unstamp_request(map()) :: map()
  def unstamp_request(%{secrets: []} = request), do: request

  def unstamp_request(request) when is_map(request) do
    Enum.reduce(@request_fields, request, fn field, acc ->
      case acc do
        %{^field => value} -> %{acc | field => unstamp_term(value)}
        _none -> acc
      end
    end)
  end

  def unstamp_request(request), do: request

  @doc """
  A response map (`%{headers: ...}`) as the recorder takes it, with its
  headers unstamped (`unstamp_term/1`). The body is the one the codec
  sent, which a step's references already left unstamped
  (`Pipelines.Runner`), and is not scanned again.
  """
  @spec unstamp_response(map()) :: map()
  def unstamp_response(%{headers: headers} = response),
    do: %{response | headers: unstamp_term(headers)}

  def unstamp_response(response), do: response

  @doc """
  A recorder's prepared request and its response, unstamped
  (`unstamp_term/1`, `unstamp_response/1`), unless the exchange's metadata
  says no step left a stamped reference in any part of it
  (`Proxy.ExchangeMetadata`'s `secrets`, which the prepared request
  carries as `metadata`): then both come back as they are, unsearched. A
  prepared request without metadata (a tunnel's, built before any
  pipeline could run) is searched.

  Which parts hold one is not used to search less: a step that copies a
  value (a Transform from a header into the body) can carry a stamp into
  a part no step wrote a secret to, so an exchange that holds one is
  searched whole.
  """
  @spec unstamp_exchange(map(), map() | nil) :: {map(), map() | nil}
  def unstamp_exchange(prepared_request, response) do
    if stamped?(prepared_request),
      do: {unstamp_term(prepared_request), unstamp_response(response)},
      else: {prepared_request, response}
  end

  defp stamped?(%{metadata: %{} = metadata}),
    do: ExchangeMetadata.get(metadata, :secrets) != []

  defp stamped?(_prepared_request), do: true

  defp marks do
    case :persistent_term.get(@marks_key, nil) do
      nil ->
        pattern = :binary.compile_pattern(@marks)
        :persistent_term.put(@marks_key, pattern)
        pattern

      pattern ->
        pattern
    end
  end

  # The raw mark alone, compiled once like `marks/0`: `references?/1` runs
  # for every header value of every request.
  defp raw_mark do
    case :persistent_term.get(@raw_mark_key, nil) do
      nil ->
        pattern = :binary.compile_pattern(@raw_mark)
        :persistent_term.put(@raw_mark_key, pattern)
        pattern

      pattern ->
        pattern
    end
  end

  defp marked?(text) when is_binary(text), do: :binary.match(text, marks()) != :nomatch
  defp marked?([head | tail]), do: marked?(head) or marked?(tail)
  defp marked?(%_{} = struct), do: struct |> Map.from_struct() |> marked?()

  defp marked?(map) when is_map(map),
    do: Enum.any?(map, fn {key, value} -> marked?(key) or marked?(value) end)

  defp marked?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> marked?()
  defp marked?(_other), do: false

  defp unstamp_in(text) when is_binary(text), do: unstamp(text)
  defp unstamp_in(list) when is_list(list), do: unstamp_list(list)

  defp unstamp_in(%module{} = struct),
    do: struct |> Map.from_struct() |> unstamp_in() |> then(&struct(module, &1))

  defp unstamp_in(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {unstamp_in(key), unstamp_in(value)} end)

  defp unstamp_in(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> unstamp_list() |> List.to_tuple()

  defp unstamp_in(other), do: other

  # An improper list (iodata) keeps its tail.
  defp unstamp_list([head | tail]), do: [unstamp_in(head) | unstamp_list(tail)]
  defp unstamp_list([]), do: []
  defp unstamp_list(tail), do: unstamp_in(tail)

  @doc """
  Whether `text` may hold a stamped reference: a secret reference as
  written or percent-encoded, stamped or not, the test `unstamp/1` makes
  before it searches. One `:binary.match/2` over `text`. The runner writes
  a body a step left out to a file only when this is false
  (`Pipelines.Runner`'s `settle_body/3`), so a file it made never holds a
  stamp and goes to the upstream and to the client as it is.
  """
  @spec may_hold_stamp?(binary()) :: boolean()
  def may_hold_stamp?(text) when is_binary(text), do: marked?(text)

  # The longest mark less one byte: a mark split across two chunks is found
  # in the end of one put before the next.
  @carry_bytes (@marks |> Enum.map(&byte_size/1) |> Enum.max()) - 1

  @doc """
  `may_hold_stamp?/1` of a text that passes a chunk at a time, as it is
  written out: `carry` is what the chunk before left (`<<>>` for the
  first), so a mark split across two chunks is found too. `:marked` at
  the first mark, else the carry for the next chunk.
  """
  @spec scan_stamp(binary(), binary()) :: :marked | {:clean, binary()}
  def scan_stamp(carry, chunk) when is_binary(carry) and is_binary(chunk) do
    text = carry <> chunk

    if marked?(text) do
      :marked
    else
      keep = min(byte_size(text), @carry_bytes)
      {:clean, binary_part(text, byte_size(text) - keep, keep)}
    end
  end

  @doc "Whether `text` holds a secret reference as written."
  @spec references?(term()) :: boolean()
  def references?(text) when is_binary(text), do: :binary.match(text, raw_mark()) != :nomatch
  def references?(_text), do: false

  @doc "Whether `text` holds a secret reference as written or percent-encoded."
  @spec references_target?(term()) :: boolean()
  def references_target?(text) when is_binary(text),
    do: marked?(text)

  def references_target?(_text), do: false

  @typedoc """
  Whose secrets a write resolves: the tenant's id, its global variables,
  or `{tenant_id, environment_id}` for a request that runs in an
  environment (`Proxy.Interceptors.PipelineHook.secret_owner/2`), so the
  value written is the one the steps resolved in.
  """
  @type owner :: String.t() | {String.t(), String.t()} | nil

  @doc "The variables of `owner`, for the functions that take a scope."
  @spec scope(owner()) :: scope()
  def scope(nil), do: nil
  def scope({tenant_id, environment_id}), do: TenantVars.scope(tenant_id, environment_id)
  def scope(tenant_id), do: TenantVars.scope(tenant_id, nil)

  @doc """
  An H1 request head resolved for the exchange whose token is `token`:
  the request line as a target, the headers block (`Name: value\\r\\n`
  lines and the terminator) as header values. `{:ok, line, block}` with
  the same binaries when there is nothing to resolve.
  """
  @spec resolve_head(binary(), binary(), String.t() | nil, token()) ::
          {:ok, binary(), binary()} | {:error, String.t()}
  def resolve_head(request_line, headers_block, tenant_id, token) do
    if token != nil and (references_target?(request_line) or references?(headers_block)) do
      scope = scope(tenant_id)

      with {:ok, line} <- resolve_target(request_line, scope, token),
           {:ok, block} <- resolve_header_value(headers_block, scope, token) do
        {:ok, line, block}
      end
    else
      {:ok, request_line, headers_block}
    end
  end

  @doc """
  A decoded header list (H2 pseudo-headers included) resolved for the
  exchange whose token is `token`: `:path` as a target, every other value
  as a header value. The same list when there is nothing to resolve.
  """
  @spec resolve_headers(pairs(), String.t() | nil, token()) ::
          {:ok, pairs()} | {:error, String.t()}
  def resolve_headers(headers, tenant_id, token) when is_list(headers) do
    if token != nil and Enum.any?(headers, fn {name, value} -> references_in?(name, value) end) do
      scope = scope(tenant_id)

      Enum.reduce_while(headers, {:ok, []}, fn {name, value}, {:ok, acc} ->
        case resolve_pair(name, value, scope, token) do
          {:ok, resolved} -> {:cont, {:ok, [{name, resolved} | acc]}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
        error -> error
      end
    else
      {:ok, headers}
    end
  end

  defp references_in?(":path", value), do: references_target?(value)
  defp references_in?(_name, value), do: references?(value)

  defp resolve_pair(":path", value, scope, token), do: resolve_target(value, scope, token)
  defp resolve_pair(_name, value, scope, token), do: resolve_header_value(value, scope, token)

  @doc "A URL (or a request target) resolved for the exchange; the same URL when it holds no reference."
  @spec resolve_url(binary(), String.t() | nil, token()) :: {:ok, binary()} | {:error, String.t()}
  def resolve_url(url, tenant_id, token) when is_binary(url) do
    if token != nil and references_target?(url),
      do: resolve_target(url, scope(tenant_id), token),
      else: {:ok, url}
  end

  @doc "A body resolved for the exchange; the same body when it holds no reference."
  @spec resolve_body(binary(), String.t() | nil, token()) ::
          {:ok, binary()} | {:error, String.t()}
  def resolve_body(body, tenant_id, token) when is_binary(body) do
    if token != nil and references?(body),
      do: replace(body, @raw, scope(tenant_id), token, fn _name, value -> {:ok, value} end),
      else: {:ok, body}
  end

  @doc "A header value resolved in `scope`: the value as it is, never one a header cannot carry."
  @spec resolve_header_value(binary(), scope(), token()) :: {:ok, binary()} | {:error, String.t()}
  def resolve_header_value(text, scope, token) when is_binary(text) do
    replace(text, @raw, scope, token, fn name, value ->
      if forbidden_octet?(value),
        do:
          {:error,
           "the value of {{secret.#{name}}} holds a CR, LF or NUL and cannot be sent in a header"},
        else: {:ok, value}
    end)
  end

  @doc "A request target or URL resolved in `scope`: both forms of the reference, the value percent-encoded."
  @spec resolve_target(binary(), scope(), token()) :: {:ok, binary()} | {:error, String.t()}
  def resolve_target(text, scope, token) when is_binary(text) do
    with {:ok, text} <- replace(text, @raw, scope, token, &encoded/2) do
      replace(text, @encoded, scope, token, &encoded/2)
    end
  end

  defp encoded(_name, value), do: {:ok, URI.encode(value, &URI.char_unreserved?/1)}

  # Every reference `pattern` finds in `text` stamped with `token` replaced
  # by what `render` makes of its value; one stamped with another token, or
  # naming what `scope` does not resolve as a secret, stays as it is. The
  # names are resolved before anything is replaced, so a failure leaves
  # `text` untouched.
  defp replace(text, _pattern, _scope, nil, _render), do: {:ok, text}

  defp replace(text, pattern, scope, token, render) do
    names =
      pattern
      |> Regex.scan(text, capture: :all_but_first)
      |> Enum.flat_map(fn
        [name, ^token] -> [name]
        _other_token -> []
      end)
      |> Enum.uniq()

    case resolve_secrets(names, scope, render) do
      {:ok, values} when values == %{} ->
        {:ok, text}

      {:ok, values} ->
        {:ok,
         Regex.replace(pattern, text, fn
           whole, name, ^token -> Map.get(values, name, whole)
           whole, _name, _other_token -> whole
         end)}

      error ->
        error
    end
  end

  # The rendered value of every name `scope` resolves as a secret; a name it
  # does not know is left out, the first failure halts.
  defp resolve_secrets(names, scope, render) do
    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, values} ->
      case resolve_secret(name, scope, render) do
        {:ok, rendered} -> {:cont, {:ok, Map.put(values, name, rendered)}}
        :unknown -> {:cont, {:ok, values}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp resolve_secret(name, scope, render) do
    case TenantVars.secret_value(name, scope) do
      {:ok, value} -> render.(name, value)
      other -> other
    end
  end

  defp forbidden_octet?(value), do: :binary.match(value, ["\r", "\n", <<0>>]) != :nomatch
end
