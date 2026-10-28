defmodule AlterneraProxy.Proxy.HttpUtilsHostPortTest do
  @moduledoc """
  `HttpUtils.parse_host_port/1` and IPv6 literals (finding REV-9 of
  `docs/PROXY_SECURITY_REVIEW.md`).

  It split on every colon and matched one or two parts only, so an IPv6
  literal raised. The forwarder calls it with the request's host once a rule
  has transformed the request, and rescued the raise by serving the request
  with every rule skipped.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.HttpUtils

  test "a name or an IPv4 address, with and without a port" do
    assert HttpUtils.parse_host_port("example.com") == {"example.com", nil}
    assert HttpUtils.parse_host_port("example.com:8080") == {"example.com", 8080}
    assert HttpUtils.parse_host_port("127.0.0.1:8112") == {"127.0.0.1", 8112}
  end

  test "a port that is not a number leaves the whole string as the host" do
    assert HttpUtils.parse_host_port("example.com:abc") == {"example.com:abc", nil}
    assert HttpUtils.parse_host_port("example.com:80x") == {"example.com:80x", nil}
  end

  test "a bracketed IPv6 literal gives the bare address, as the forwarder holds it" do
    assert HttpUtils.parse_host_port("[::1]") == {"::1", nil}
    assert HttpUtils.parse_host_port("[::1]:8080") == {"::1", 8080}
    assert HttpUtils.parse_host_port("[2001:db8::2]:443") == {"2001:db8::2", 443}
  end

  test "a bare IPv6 literal is a host with no port" do
    assert HttpUtils.parse_host_port("::1") == {"::1", nil}
    assert HttpUtils.parse_host_port("2001:db8::2") == {"2001:db8::2", nil}
  end

  test "a bracket that is not closed, or is followed by something else, is left whole" do
    assert HttpUtils.parse_host_port("[::1") == {"[::1", nil}
    assert HttpUtils.parse_host_port("[::1]x") == {"[::1]x", nil}
    assert HttpUtils.parse_host_port("[::1]:abc") == {"[::1]:abc", nil}
  end

  test "anything that is not a string" do
    assert HttpUtils.parse_host_port(nil) == {nil, nil}
  end
end
