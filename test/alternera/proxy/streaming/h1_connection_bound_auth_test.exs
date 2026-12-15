defmodule Alternera.Proxy.Streaming.H1ConnectionBoundAuthTest do
  @moduledoc """
  G8: an upstream connection an NTLM or persistent Negotiate exchange signed
  in is retired, not pooled, so the next client's request never runs on it
  as the user who signed in (`H1ConnectionPool.retire_if_connection_bound/4`).
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.{H1Connection, H1ConnectionPool}

  defp retired?(request_headers, status, response_headers) do
    conn = %H1Connection{host: "intranet", port: 80, drained?: true}

    H1ConnectionPool.retire_if_connection_bound(conn, request_headers, status, response_headers)
    |> H1Connection.confirm_drain() == :discard
  end

  test "an NTLM or Negotiate request that is not challenged retires the connection" do
    assert retired?([{"authorization", "NTLM TlRMTVNTUAADAAAA"}], 200, [])
    assert retired?([{"authorization", "negotiate YIIGhgYGKwYBBQUCoIIGej"}], 404, [])
  end

  test "a challenge leg keeps the connection: it is not signed in" do
    refute retired?([{"authorization", "NTLM TlRMTVNTUAABAAAA"}], 401, [
             {"www-authenticate", "NTLM TlRMTVNTUAACAAAA"}
           ])
  end

  test "Persistent-Auth: true retires the connection whatever the request" do
    assert retired?([], 200, [{"persistent-auth", "true"}])
    refute retired?([], 200, [{"persistent-auth", "false"}])
  end

  test "request-bound schemes keep the connection" do
    refute retired?([{"authorization", "Bearer abc"}], 200, [])
    refute retired?([{"authorization", "Basic dTpw"}], 200, [])
    refute retired?([], 200, [])
  end
end
