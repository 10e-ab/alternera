defmodule ReactiveProxy.Pipelines.WireSecrets do
  @moduledoc """
  Resolves secret references where bytes leave the proxy.

  A pipeline step never resolves `{{secret.NAME}}`: the reference stays
  as written through every step, in the exchange, the executions, the
  step outputs, the preview and the recording (`Pipelines.TenantVars`).
  The value is put in only at the last moment, by the code that writes
  the request to a socket, after the recording has taken the unresolved
  form: the H1 pool's head send and the H2→H1 bridge
  (`H1Connection.send_request_head/3`'s callers), the H2 holder's stream
  open (`H2HolderCodec`, `H1ToH2Translator`), the WebSocket upgrade's
  request, a request body `Streaming.BodyRewrite` re-encodes, and the
  preview's "call upstream now" (`Pipelines.PreviewUpstream`). A Request
  step sends its call unresolved over the loopback
  (`Proxy.ForwardCall`); the child exchange records it so and resolves
  at its own upstream write.

  Where a reference sits decides the form it takes and the value it is
  replaced with:

    * a header value (`resolve_header_value/2`, `resolve_headers/2`, the
      block of `resolve_head/3`): the reference as written; a value with
      a CR, LF or NUL is refused, since it would end the line or the
      head (`Bridge.HeaderTranslator.forbidden_octet?/1`);
    * a request target or URL (`resolve_target/2`, `resolve_url/2`, the
      line of `resolve_head/3`, `:path` in `resolve_headers/2`): the
      reference as written or percent-encoded (`%7B%7Bsecret.NAME%7D%7D`,
      as a step's query or path builder encodes it); the value is
      percent-encoded, unreserved characters kept, so it stays one path
      segment or one query value;
    * a body (`resolve_body/2`): the reference as written, the value as
      it is.

  A reference naming a secret the tenant defines is replaced. One naming
  nothing, or a plain variable, is left as it stands: it is text the
  client or a step wrote, not a reference the proxy owns. A secret that
  cannot be decrypted is an error, as is a value a header cannot carry:
  the caller fails the request (a 502 at a door, a failed call in a
  step); a header is never dropped silently, since a request sent
  without its credential is worse than one not sent.

  Nothing here depends on which pipeline, if any, put the reference
  there: a client that sends `{{secret.NAME}}` itself gets it resolved
  too. That is accepted (the alternative, a per-exchange token in the
  reference, is noted in `specs/046-pipeline-variables/socket-swap-evaluation.md`).

  The tenant's variables are read once per call that finds a reference
  (`TenantVars.scope/2`, an ETS read); a request without `{{secret.`
  costs one `:binary.match/2` per text.
  """

  alias ReactiveProxy.Pipelines.TenantVars

  @raw ~r/\{\{secret\.([A-Z0-9_]+)\}\}/
  # Only the hex digits of the escapes take either case: `secret` and the
  # name are matched as `@raw` matches them, and the four marks below are
  # exactly the prefixes this pattern can start with.
  @encoded ~r/%7[Bb]%7[Bb]secret\.([A-Z0-9_]+)%7[Dd]%7[Dd]/
  @raw_mark "{{secret."
  @encoded_marks ["%7B%7Bsecret.", "%7b%7bsecret.", "%7B%7bsecret.", "%7b%7Bsecret."]

  @type scope :: TenantVars.scope() | nil
  @type pairs :: [{String.t(), String.t()}]

  @doc "Whether `text` holds a secret reference as written."
  @spec references?(term()) :: boolean()
  def references?(text) when is_binary(text), do: :binary.match(text, @raw_mark) != :nomatch
  def references?(_text), do: false

  @doc "Whether `text` holds a secret reference as written or percent-encoded."
  @spec references_target?(term()) :: boolean()
  def references_target?(text) when is_binary(text),
    do: references?(text) or :binary.match(text, @encoded_marks) != :nomatch

  def references_target?(_text), do: false

  @doc "The tenant's variables, for the functions that take a scope."
  @spec scope(String.t() | nil) :: scope()
  def scope(nil), do: nil
  def scope(tenant_id), do: TenantVars.scope(tenant_id, TenantVars.environment(nil))

  @doc """
  An H1 request head resolved: the request line as a target, the headers
  block (`Name: value\\r\\n` lines and the terminator) as header values.
  `{:ok, line, block}` with the same binaries when there is nothing to
  resolve.
  """
  @spec resolve_head(binary(), binary(), String.t() | nil) ::
          {:ok, binary(), binary()} | {:error, String.t()}
  def resolve_head(request_line, headers_block, tenant_id) do
    if references_target?(request_line) or references?(headers_block) do
      scope = scope(tenant_id)

      with {:ok, line} <- resolve_target(request_line, scope),
           {:ok, block} <- resolve_header_value(headers_block, scope) do
        {:ok, line, block}
      end
    else
      {:ok, request_line, headers_block}
    end
  end

  @doc """
  A decoded header list (H2 pseudo-headers included) resolved: `:path`
  as a target, every other value as a header value. The same list when
  there is nothing to resolve.
  """
  @spec resolve_headers(pairs(), String.t() | nil) :: {:ok, pairs()} | {:error, String.t()}
  def resolve_headers(headers, tenant_id) when is_list(headers) do
    if Enum.any?(headers, fn {name, value} -> references_in?(name, value) end) do
      scope = scope(tenant_id)

      Enum.reduce_while(headers, {:ok, []}, fn {name, value}, {:ok, acc} ->
        case resolve_pair(name, value, scope) do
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

  defp resolve_pair(":path", value, scope), do: resolve_target(value, scope)
  defp resolve_pair(_name, value, scope), do: resolve_header_value(value, scope)

  @doc "A URL (or a request target) resolved for `tenant_id`; the same URL when it holds no reference."
  @spec resolve_url(binary(), String.t() | nil) :: {:ok, binary()} | {:error, String.t()}
  def resolve_url(url, tenant_id) when is_binary(url) do
    if references_target?(url), do: resolve_target(url, scope(tenant_id)), else: {:ok, url}
  end

  @doc "A body resolved for `tenant_id`; the same body when it holds no reference."
  @spec resolve_body(binary(), String.t() | nil) :: {:ok, binary()} | {:error, String.t()}
  def resolve_body(body, tenant_id) when is_binary(body) do
    if references?(body), do: resolve_body_in(body, scope(tenant_id)), else: {:ok, body}
  end

  @doc "A header value resolved in `scope`: the value as it is, never one a header cannot carry."
  @spec resolve_header_value(binary(), scope()) :: {:ok, binary()} | {:error, String.t()}
  def resolve_header_value(text, scope) when is_binary(text) do
    replace(text, @raw, scope, fn name, value ->
      if forbidden_octet?(value),
        do:
          {:error,
           "the value of {{secret.#{name}}} holds a CR, LF or NUL and cannot be sent in a header"},
        else: {:ok, value}
    end)
  end

  @doc "A request target or URL resolved in `scope`: both forms of the reference, the value percent-encoded."
  @spec resolve_target(binary(), scope()) :: {:ok, binary()} | {:error, String.t()}
  def resolve_target(text, scope) when is_binary(text) do
    with {:ok, text} <- replace(text, @raw, scope, &encoded/2) do
      replace(text, @encoded, scope, &encoded/2)
    end
  end

  defp encoded(_name, value), do: {:ok, URI.encode(value, &URI.char_unreserved?/1)}

  defp resolve_body_in(body, scope),
    do: replace(body, @raw, scope, fn _name, value -> {:ok, value} end)

  # Every reference `pattern` finds in `text` replaced by what `render`
  # makes of its value; a reference `scope` does not resolve as a secret
  # stays as it is. The names are resolved before anything is replaced, so
  # a failure leaves `text` untouched.
  defp replace(text, pattern, scope, render) do
    names =
      pattern
      |> Regex.scan(text, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()

    case names do
      [] ->
        {:ok, text}

      names ->
        Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, values} ->
          case TenantVars.secret_value(name, scope) do
            {:ok, value} ->
              case render.(name, value) do
                {:ok, rendered} -> {:cont, {:ok, Map.put(values, name, rendered)}}
                {:error, _reason} = error -> {:halt, error}
              end

            :unknown ->
              {:cont, {:ok, values}}

            {:error, _reason} = error ->
              {:halt, error}
          end
        end)
        |> case do
          {:ok, values} when values == %{} ->
            {:ok, text}

          {:ok, values} ->
            {:ok,
             Regex.replace(pattern, text, fn whole, name ->
               Map.get(values, name, whole)
             end)}

          error ->
            error
        end
    end
  end

  defp forbidden_octet?(value), do: :binary.match(value, ["\r", "\n", <<0>>]) != :nomatch
end
