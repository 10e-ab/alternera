defmodule AlterneraProxy.Matching.URL do
  @moduledoc """
  The request URL a `url` condition compares against, and the
  normalisation both sides of that comparison go through.

  `normalized_request_url/1` and `strip_query_params/1` are called by name
  from compiled test modules stored as bytecode (through the
  `Testing.ConditionEvaluator` shims), which bake normalised url patterns
  into function heads against them. Their answers are part of the stored
  modules' meaning: change them only together with
  `AlterneraProxy.Matching.semantics_version/0`.
  """

  alias AlterneraProxy.Proxy.HttpUtils

  @doc """
  Builds the full request URL from the request's scheme, host, port, path
  and query string. A default port (80 for http, 443 for https) and a
  missing port are left out.
  """
  @spec build_request_url(map()) :: String.t()
  def build_request_url(request) do
    scheme = request[:scheme] || "http"
    host = request[:host] || HttpUtils.get_host_from_request(request)
    path = extract_path_from_request(request)
    query_string = request[:query_string] || ""
    port = request[:port]

    base_url = build_url_with_port(scheme, host, port, path)
    if query_string != "", do: "#{base_url}?#{query_string}", else: base_url
  end

  @doc """
  `build_request_url/1` piped through `normalize_url/1`: the URL url
  conditions compare against.
  """
  @spec normalized_request_url(map()) :: String.t()
  def normalized_request_url(request) do
    request |> build_request_url() |> normalize_url()
  end

  @doc """
  The request path: `:path`, else the path of a legacy `:uri` field, else
  `"/"`.
  """
  @spec extract_path_from_request(map()) :: String.t()
  def extract_path_from_request(request) do
    cond do
      path = request[:path] -> path
      uri = request[:uri] -> extract_path_from_uri(uri)
      true -> "/"
    end
  end

  defp extract_path_from_uri({:abs_path, path}), do: path
  defp extract_path_from_uri({:absoluteURI, _scheme, _host, _port, path}), do: path

  defp extract_path_from_uri(uri) when is_binary(uri) do
    if String.starts_with?(uri, "/") do
      uri
    else
      case URI.parse(uri) do
        %URI{path: path} when is_binary(path) -> path
        _ -> "/"
      end
    end
  end

  defp extract_path_from_uri(_), do: "/"

  defp build_url_with_port(scheme, host, port, path) when port in [nil, 80] and scheme == "http",
    do: "#{scheme}://#{host}#{path}"

  defp build_url_with_port(scheme, host, port, path)
       when port in [nil, 443] and scheme == "https",
       do: "#{scheme}://#{host}#{path}"

  defp build_url_with_port(scheme, host, nil, path), do: "#{scheme}://#{host}#{path}"
  defp build_url_with_port(scheme, host, port, path), do: "#{scheme}://#{host}:#{port}#{path}"

  @doc """
  Normalizes a URL: default ports are stripped and a missing path becomes
  `"/"`. A string without a host is returned unchanged.
  """
  @spec normalize_url(term()) :: term()
  def normalize_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: nil} -> url
      uri -> build_normalized_url(uri)
    end
  end

  def normalize_url(url), do: url

  defp build_normalized_url(%URI{
         scheme: scheme,
         host: host,
         port: port,
         path: path,
         query: query
       }) do
    normalized_path = path || "/"
    base = build_url_base(scheme, host, port)
    if query, do: "#{base}#{normalized_path}?#{query}", else: "#{base}#{normalized_path}"
  end

  defp build_url_base("https", host, 443), do: "https://#{host}"
  defp build_url_base("http", host, 80), do: "http://#{host}"
  defp build_url_base(scheme, host, nil), do: "#{scheme}://#{host}"
  defp build_url_base(scheme, host, port), do: "#{scheme}://#{host}:#{port}"

  @doc """
  Strips the query string from a URL.
  """
  @spec strip_query_params(term()) :: term()
  def strip_query_params(url) when is_binary(url) do
    case String.split(url, "?", parts: 2) do
      [base, _query] -> base
      [base] -> base
    end
  end

  def strip_query_params(url), do: url
end
