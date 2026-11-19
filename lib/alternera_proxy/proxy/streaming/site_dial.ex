defmodule AlterneraProxy.Proxy.Streaming.SiteDial do
  @moduledoc """
  Which dials are a reverse site's own: a dial to the site's configured
  upstream (`reverse_trusted?: true`) by a request of that site
  (`reverse_site_id`). Such a dial gets connections of the site's own, an
  HTTP/1.1 pool (`H1ConnectionPool`) and HTTP/2 connections
  (`H2ConnectionHolder`), sized by the site. Any other dial, a site id on an
  untrusted or `:reserved` one included, uses the tenant's.

  The one place the rule lives, so the HTTP/1.1 pool, the HTTP/2 holders and
  the bridges between them agree on which dials are the site's.
  """

  @doc "The site whose connections the dial uses, or nil for the tenant's."
  @spec site_id(keyword()) :: String.t() | nil
  def site_id(opts) do
    case {Keyword.get(opts, :reverse_trusted?, false), Keyword.get(opts, :reverse_site_id)} do
      {true, site_id} when is_binary(site_id) -> site_id
      _ -> nil
    end
  end

  @doc """
  The acquire options for a dial of trust `trust` by a request of
  `site_id` (nil on the forward door): `reverse_trusted?`, and the site
  when the dial is the site's own.
  """
  @spec opts(boolean() | :reserved, String.t() | nil) :: keyword()
  def opts(true, site_id) when is_binary(site_id),
    do: [reverse_trusted?: true, reverse_site_id: site_id]

  def opts(trust, _site_id), do: [reverse_trusted?: trust]
end
