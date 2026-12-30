defmodule Alternera.Assistant.Agent.PinnedCall do
  @moduledoc """
  The Req adapter of a call to a tenant's own model server (`Agent.Sse`):
  dials the address in the URL, which was checked
  (`Assistant.Backends.api_config/2`), over a connection of the call's own,
  and names the server for the `Host` header, SNI and certificate
  verification.

  Req can do that itself with `connect_options: [hostname: name]`, but it
  starts a connection pool, with atoms, processes and tables of its own,
  for each value of those and never stops one: every name a tenant typed
  stayed until the node was restarted.

  The answer is read by the request's `into:` function, as Req's own
  adapter calls it (`{:halt, _}` ends the read).
  """

  # As Mint's own default for the dial.
  @connect_timeout_ms 30_000

  # Interim responses (100, 103) read ahead of the answer.
  @max_interim_responses 8

  @doc """
  The request options of a call to a server called `name`. The name goes
  where Req keeps it; only Req's own adapter would start a pool for it.
  """
  @spec options(String.t()) :: keyword()
  def options(name) when is_binary(name),
    do: [adapter: __MODULE__, connect_options: [hostname: name]]

  @doc "Runs the request, as a Req adapter does."
  @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(%Req.Request{url: url} = request) do
    name = Keyword.fetch!(request.options.connect_options, :hostname)

    with {:ok, scheme} <- scheme(url.scheme),
         {:ok, conn} <-
           Mint.HTTP.connect(scheme, url.host, url.port,
             hostname: name,
             protocols: [:http1],
             mode: :passive,
             transport_opts: [timeout: @connect_timeout_ms, inet6: ipv6?(url.host)]
           ) do
      try do
        exchange(conn, request)
      after
        Mint.HTTP.close(conn)
      end
    else
      {:error, reason} -> {request, error(reason)}
    end
  end

  defp ipv6?(address), do: match?({:ok, _}, :inet.parse_ipv6strict_address(to_charlist(address)))

  defp scheme("http"), do: {:ok, :http}
  defp scheme("https"), do: {:ok, :https}
  defp scheme(other), do: {:error, ArgumentError.exception("no #{inspect(other)} calls")}

  defp exchange(conn, %Req.Request{url: url} = request) do
    method = request.method |> to_string() |> String.upcase()
    path = (url.path || "/") <> if(url.query, do: "?" <> url.query, else: "")
    headers = Req.get_headers_list(request)
    body = request.body && IO.iodata_to_binary(request.body)

    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} -> read(conn, ref, {request, Req.Response.new()}, 0)
      {:error, _conn, reason} -> {request, error(reason)}
    end
  end

  defp read(conn, ref, {request, _response} = acc, interim) do
    case Mint.HTTP.recv(conn, 0, Map.get(request.options, :receive_timeout, 15_000)) do
      {:ok, conn, parts} ->
        case take(parts, ref, acc, interim) do
          {:cont, acc, interim} -> read(conn, ref, acc, interim)
          {:done, acc} -> acc
          {:error, reason} -> {request, error(reason)}
        end

      {:error, _conn, reason, _parts} ->
        {request, error(reason)}
    end
  end

  defp take([], _ref, acc, interim), do: {:cont, acc, interim}

  defp take([part | rest], ref, {request, response} = acc, interim) do
    case part do
      {:status, ^ref, status} ->
        take(rest, ref, {request, %{response | status: status}}, interim)

      {:headers, ^ref, _headers} when response.status in 100..199 ->
        if interim < @max_interim_responses,
          do: take(rest, ref, acc, interim + 1),
          else: {:error, RuntimeError.exception("too many interim responses")}

      {:headers, ^ref, headers} ->
        response = Enum.reduce(headers, response, &put_header/2)
        take(rest, ref, {request, response}, interim)

      {:data, ^ref, data} ->
        case request.into.({:data, data}, acc) do
          {:cont, acc} -> take(rest, ref, acc, interim)
          {:halt, acc} -> {:done, acc}
        end

      {:done, ^ref} ->
        {:done, acc}

      {:error, ^ref, reason} ->
        {:error, reason}
    end
  end

  defp put_header({name, value}, response) do
    # Mint gives a response's names in lower case.
    %{response | headers: Map.update(response.headers, name, [value], &(&1 ++ [value]))}
  end

  # As Req's own adapter reports it.
  defp error(%Mint.TransportError{reason: reason}),
    do: Req.TransportError.exception(reason: reason)

  defp error(reason), do: reason
end
