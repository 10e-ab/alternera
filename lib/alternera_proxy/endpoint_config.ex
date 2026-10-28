defmodule AlterneraProxy.EndpointConfig do
  @moduledoc """
  What the core reads about the web endpoint: its application environment
  (the configured host, `secret_key_base`), its `:http` settings and its
  public URL.

  The core does not name the endpoint module. `config/config.exs` names it
  under `:web_endpoint`, and every function here reads through that, so
  `lib/alternera_proxy/` keeps no reference into `lib/alternera_proxy_web/`
  (`AlterneraProxy.Application` is the one module that starts both sides).
  """

  @doc """
  The endpoint's application environment, as
  `Application.get_env(:alternera_proxy, endpoint)` returns it: `default`
  when it has none.
  """
  @spec env(term()) :: term()
  def env(default \\ nil), do: Application.get_env(:alternera_proxy, endpoint(), default)

  @doc "The endpoint's `:http` settings as it runs (`c:Phoenix.Endpoint.config/1`)."
  @spec http() :: keyword() | nil
  def http, do: endpoint().config(:http)

  @doc "The endpoint's public URL, without a trailing slash (`c:Phoenix.Endpoint.url/0`)."
  @spec url() :: String.t()
  def url, do: endpoint().url()

  @doc """
  The public URL of the path made of `segments`, each encoded as a `~p`
  sigil encodes an interpolated segment: `url(["confirm_change", token])`
  is what `url(~p"/confirm_change/\#{token}")` gives.
  """
  @spec url([String.t()]) :: String.t()
  def url(segments) when is_list(segments) do
    url() <> "/" <> Enum.map_join(segments, "/", &encode_segment/1)
  end

  defp encode_segment(segment), do: URI.encode(segment, &URI.char_unreserved?/1)

  defp endpoint, do: Application.fetch_env!(:alternera_proxy, :web_endpoint)
end
