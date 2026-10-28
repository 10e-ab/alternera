defmodule AlterneraProxy.ReverseProxy.SiteCache.Matcher do
  @moduledoc """
  Hostname normalization for the reverse proxy's site lookup: the step
  `AlterneraProxy.ReverseProxy.SiteCache.match/1` runs before it reads the
  `:reverse_proxy_vhosts` table, and the form the listener logs an SNI in.
  The matching rules themselves live in `SiteCache.match/1`.
  """

  @doc """
  Normalizes a raw SNI/Host hostname: charlists become binaries, the
  result is lowercased and trailing dots are stripped. Returns `nil` for
  `nil`/empty/non-hostname input.
  """
  @spec normalize(String.t() | charlist() | nil) :: String.t() | nil
  def normalize(nil), do: nil

  def normalize(hostname) when is_list(hostname) do
    normalize(List.to_string(hostname))
  rescue
    ArgumentError -> nil
  end

  def normalize(hostname) when is_binary(hostname) do
    case hostname |> String.downcase() |> String.trim_trailing(".") do
      "" -> nil
      normalized -> normalized
    end
  end

  def normalize(_other), do: nil
end
