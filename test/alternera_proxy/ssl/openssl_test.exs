defmodule AlterneraProxy.SSL.OpenSSLTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.OpenSSL

  test "returns the output and the exit status" do
    assert {output, 0} = OpenSSL.cmd(["version"])
    assert output =~ "SSL"
  end

  test "a failing command returns its status, and its stderr on request" do
    assert {"", status} = OpenSSL.cmd(["x509", "-in", "/nonexistent/cert.pem", "-noout"])
    assert status != 0

    assert {output, status} =
             OpenSSL.cmd(["x509", "-in", "/nonexistent/cert.pem", "-noout"],
               stderr_to_stdout: true
             )

    assert status != 0
    assert output != ""
  end

  @tag :capture_log
  test "a command that does not finish is killed at the deadline" do
    # `openssl base64` with no input file reads stdin, which never ends here.
    started = System.monotonic_time(:millisecond)

    assert {_output, :timeout} = OpenSSL.cmd(["base64"], timeout_ms: 300)

    assert System.monotonic_time(:millisecond) - started < 5_000
    # Nothing from the port is left behind in the caller's mailbox.
    refute_receive _, 50
  end
end
