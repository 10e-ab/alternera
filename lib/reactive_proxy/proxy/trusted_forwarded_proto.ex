defmodule ReactiveProxy.Proxy.TrustedForwardedProto do
  @moduledoc false

  # Returns true only when X-Forwarded-Proto: https AND the inbound peer is a
  # loopback address. The loopback check is the trust boundary — without it any
  # remote client could spoof the header and force wss:// upstream.
  @spec https?(map()) :: boolean()
  def https?(%{headers: headers, client_ip: client_ip}) do
    loopback?(client_ip) and forwarded_scheme(headers) == "https"
  end

  def https?(_), do: false

  @spec loopback?(String.t()) :: boolean()
  def loopback?("127.0.0.1"), do: true
  def loopback?("::1"), do: true
  def loopback?("localhost"), do: true
  def loopback?(_), do: false

  defp forwarded_scheme(headers) do
    case get_header_value(headers, "x-forwarded-proto") do
      value when is_binary(value) ->
        # Chained headers like "https, http" — only the first (original client) scheme matters.
        value |> String.split(",", parts: 2) |> List.first() |> String.trim() |> String.downcase()

      _ ->
        nil
    end
  end

  defp get_header_value(headers, name) do
    name_lower = String.downcase(name)

    case Enum.find(headers, fn {k, _} -> String.downcase(k) == name_lower end) do
      {_, values} when is_list(values) -> List.first(values)
      {_, value} -> value
      nil -> nil
    end
  end
end
