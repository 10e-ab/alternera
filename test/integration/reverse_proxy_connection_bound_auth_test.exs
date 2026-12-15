defmodule Alternera.Integration.ReverseProxyConnectionBoundAuthTest do
  @moduledoc """
  G8: a pooled upstream connection is shared by every visitor of a site. An
  origin that authenticates the connection (NTLM, persistent Negotiate)
  would answer the next visitor's request on it as the user who signed in,
  so such a connection is retired instead of going back to the pool.
  """

  # async: false — shared reverse listeners and the site cache are global.
  use Alternera.DataCase, async: false

  import Alternera.ReverseProxyTestHelpers

  @moduletag :integration
  @moduletag :reverse_proxy

  defp setup_site(upstream_opts) do
    upstream = start_upstream!([keep_alive: true] ++ upstream_opts)
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("ntlm")
    create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)
    %{upstream: upstream, http_port: listeners.http_port, host: host}
  end

  defp get(ctx, headers) do
    assert {:ok, %{status: 200}} =
             h1_request(ctx.http_port, "GET", "/", [{"Host", ctx.host} | headers])
  end

  test "an NTLM-authenticated connection is not handed to the next client" do
    ctx = setup_site([])

    get(ctx, [])
    get(ctx, [])
    assert upstream_connection_count(ctx.upstream) == 1

    get(ctx, [{"Authorization", "NTLM TlRMTVNTUAADAAAAGAAYAEgAAAA="}])
    assert upstream_connection_count(ctx.upstream) == 1

    # The anonymous client after it gets a fresh connection.
    get(ctx, [])
    assert upstream_connection_count(ctx.upstream) == 2
  end

  test "an origin that keeps authentication on the connection gets no reuse" do
    ctx = setup_site(response_headers: [{"Persistent-Auth", "true"}])

    get(ctx, [])
    get(ctx, [])
    assert upstream_connection_count(ctx.upstream) == 2
  end
end
