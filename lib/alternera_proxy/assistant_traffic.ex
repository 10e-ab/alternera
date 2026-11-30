defmodule AlterneraProxy.AssistantTraffic do
  @moduledoc """
  The assistant's own model calls, recorded as exchanges (Admin → Assistant →
  Assistant, **Record the assistant's model calls**).

  With the setting on, an API backend's call for a conversation in the
  chosen tenant goes through the proxy's forward door
  (`AlterneraProxy.Assistant.Agent.Sse`, `Proxy.InternalHttpClient`) on an
  internal token that says it is one (`Proxy.InternalAuth`'s
  `:assistant_traffic`). Only the token can say so: a header a client sends
  proves nothing. On such a request the proxy

    * skips the tenant's pipelines and mocks and waits up to ten minutes for
      the upstream (`Streaming.H1PoolForwarder`);
    * records the exchange with the request header `alternera-assistant-traffic: 1`
      and its credential headers (`secret_headers/0`) redacted, whatever the
      tenant's redaction lists say (`recorded_headers/2`, applied by
      `Streaming.Recording`). Every other recorded request loses a marker its
      client sent.

  The recorded marker is how the rest of the proxy tells such an exchange
  apart: the assistant never reads one. `Proxy.Preparations.HideAssistantTraffic`
  leaves them out of every exchange read made with a conversation key, the
  MCP endpoint refuses a tool call that names one by id
  (`AlterneraProxyWeb.Plugs.McpNormalizeInput`), a pipeline preview refuses a
  linked copy of one, and the page context drops a selected one
  (`Assistant.PageContext.without_assistant_traffic/1`). Otherwise the
  assistant could read its own calls, whose bodies hold the whole
  conversation, and each read would be recorded again.

  The header is not under the `alternera-proxy-` prefix: that prefix joins
  the control family (test labels, test conditions,
  `Proxy.Interceptors.TestHook.control_header_key?/1`). It is never sent
  upstream: the proxy adds it to the recorded copy only.
  """

  @header "alternera-assistant-traffic"

  # Every header a model API takes its key in.
  @secret_headers ~w(authorization x-api-key api-key proxy-authorization)

  @redacted_value "[REDACTED]"

  @doc "The marker header's name, in lower case."
  @spec header() :: String.t()
  def header, do: @header

  @doc """
  The request headers to record (a map): with the marker in lower case and
  the credential headers redacted when the request is the assistant's own
  call (`assistant_call?`, said by its internal token); without any marker,
  in any case, when it is not.
  """
  @spec recorded_headers(map(), boolean()) :: map()
  def recorded_headers(headers, assistant_call?) when is_map(headers) do
    unmarked = Map.reject(headers, fn {name, _value} -> marker_name?(name) end)

    if assistant_call?,
      do: unmarked |> Map.put(@header, "1") |> redact(),
      else: unmarked
  end

  def recorded_headers(headers, _assistant_call?), do: headers

  @doc "The credential headers always redacted on a marked request."
  @spec secret_headers() :: [String.t()]
  def secret_headers, do: @secret_headers

  @doc """
  Whether `headers` (a map or a list of pairs, any case) carry the marker.
  """
  @spec marked?(map() | [{String.t(), term()}] | nil) :: boolean()
  def marked?(headers) when is_map(headers) or is_list(headers) do
    Enum.any?(headers, fn
      {name, _value} -> marker_name?(name)
      _other -> false
    end)
  end

  def marked?(_headers), do: false

  defp marker_name?(name) when is_binary(name) or is_atom(name),
    do: AlterneraProxy.HeaderUtils.downcase(to_string(name)) == @header

  defp marker_name?(_name), do: false

  @doc """
  `headers` with every credential header (`secret_headers/0`) redacted when
  they carry the marker; as they are otherwise.
  """
  @spec redact(map()) :: map()
  def redact(headers) when is_map(headers) do
    if marked?(headers) do
      Map.new(headers, fn {name, value} ->
        if AlterneraProxy.HeaderUtils.downcase(to_string(name)) in @secret_headers,
          do: {name, @redacted_value},
          else: {name, value}
      end)
    else
      headers
    end
  end

  def redact(headers), do: headers

  @doc """
  Whether a recorded exchange is the assistant's own model call: its
  recorded request headers carry the marker.
  """
  @spec exchange?(map() | nil) :: boolean()
  def exchange?(%{request_headers: headers}), do: marked?(headers)
  def exchange?(_exchange), do: false

  @doc "What a tool answers when asked for one of these exchanges by id."
  @spec refusal() :: String.t()
  def refusal,
    do:
      "This exchange is one of the assistant's own model calls, recorded by the " <>
        "\"Record the assistant's model calls\" setting. The assistant does not read its " <>
        "own model calls; a person can open it in the monitor."
end
