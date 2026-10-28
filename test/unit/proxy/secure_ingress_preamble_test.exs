defmodule AlterneraProxy.Proxy.SecureIngress.PreambleTest do
  @moduledoc """
  T002 (feature 030) — contract tests for the `rpsr/1` channel-auth preamble
  parser, per `specs/030-relay-channel-auth/contracts/preamble_protocol.md`
  §2–§3 and the §5 golden vector (89 bytes, shared with the relay repo's
  builder test — the cross-repo contract gate).

  TDD (RED, Phase 3.2): written BEFORE
  `AlterneraProxy.Proxy.SecureIngress.Preamble` exists. The parser is pure:

      parse(binary) :: {:ok, fields, rest} | :incomplete | {:error, reason}

  where `fields` is `%{auth: {scheme, value} | nil, client_ip: binary | nil,
  client_port: integer | nil}`, `rest` is the over-read prefix of the
  verbatim client stream (contract §2 over-read), and `:incomplete` is
  distinguishable from every invalid case so the caller can read more.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.SecureIngress.Preamble

  # Contract §5: client 10.1.2.3:54321, user "relay-user", password
  # "hunter2"; base64("relay-user:hunter2") = "cmVsYXktdXNlcjpodW50ZXIy".
  @golden "RPSR/1\r\n" <>
            "auth: basic cmVsYXktdXNlcjpodW50ZXIy\r\n" <>
            "client-ip: 10.1.2.3\r\n" <>
            "client-port: 54321\r\n" <>
            "\r\n"

  describe "golden vector (contract §5)" do
    test "the vector is the documented 89 bytes" do
      assert byte_size(@golden) == 89
    end

    test "parses to the documented fields with an empty rest" do
      assert {:ok, fields, ""} = Preamble.parse(@golden)
      assert fields.auth == {"basic", "cmVsYXktdXNlcjpodW50ZXIy"}
      assert fields.client_ip == "10.1.2.3"
      assert fields.client_port == 54_321
    end

    test "over-read: bytes after the terminator come back verbatim in rest (§5 second case)" do
      suffix = "GET http://example.test/ HTTP/1.1\r\nHost: example.test\r\n\r\n"

      assert {:ok, fields, ^suffix} = Preamble.parse(@golden <> suffix)
      assert fields.auth == {"basic", "cmVsYXktdXNlcjpodW50ZXIy"}
    end

    test "over-read survives arbitrary binary payloads (h2 preface)" do
      preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" <> <<0::24, 4::8, 0::8, 0::32>>

      assert {:ok, _fields, ^preface} = Preamble.parse(@golden <> preface)
    end
  end

  describe "incomplete input is distinguishable from invalid (read-more support)" do
    test "a strict prefix of the golden vector is :incomplete, never an error" do
      # Every prefix short of the full preamble must ask for more bytes —
      # the relay's write may be split across TLS records at any offset.
      for cut <- [1, 7, 8, 20, byte_size(@golden) - 1] do
        prefix = binary_part(@golden, 0, cut)

        assert Preamble.parse(prefix) == :incomplete,
               "prefix of #{cut} bytes must be :incomplete, got: " <>
                 inspect(Preamble.parse(prefix))
      end
    end

    test "a magic-only preamble missing its terminator is :incomplete" do
      assert Preamble.parse("RPSR/1\r\n") == :incomplete
    end

    test "the minimal empty preamble (magic + terminator) parses with nil fields" do
      assert {:ok, fields, ""} = Preamble.parse("RPSR/1\r\n\r\n")
      assert fields.auth == nil
      assert fields.client_ip == nil
      assert fields.client_port == nil
    end
  end

  describe "cap (contract §2: 4096 bytes including the terminator)" do
    test "a terminator-less buffer past the cap is {:error, :cap_exceeded}" do
      big = "RPSR/1\r\nx-fill: " <> String.duplicate("a", 5_000)
      assert Preamble.parse(big) == {:error, :cap_exceeded}
    end

    test "a preamble whose terminator lands past the cap is refused" do
      filler = "x-fill: " <> String.duplicate("a", 4_200) <> "\r\n"
      assert Preamble.parse("RPSR/1\r\n" <> filler <> "\r\n") == {:error, :cap_exceeded}
    end

    test "a preamble just under the cap parses" do
      # 8 (magic) + field line + 2 (terminator) == 4096 exactly.
      value_len = 4_096 - 8 - 2 - byte_size("x-fill: \r\n")
      filler = "x-fill: " <> String.duplicate("a", value_len) <> "\r\n"
      preamble = "RPSR/1\r\n" <> filler <> "\r\n"
      assert byte_size(preamble) == 4_096

      assert {:ok, _fields, ""} = Preamble.parse(preamble)
    end
  end

  describe "magic" do
    test "a wrong magic line is {:error, :bad_magic}" do
      assert Preamble.parse("XPSR/1\r\n\r\n") == {:error, :bad_magic}
    end

    test "the magic is case-sensitive" do
      assert Preamble.parse("rpsr/1\r\n\r\n") == {:error, :bad_magic}
    end

    test "bytes that already diverge from the magic refuse without waiting for more" do
      # A non-preamble client (or garbage) must be refused as soon as the
      # divergence is visible — not held until the head deadline expires.
      assert Preamble.parse("GET http://example.test/ HTTP/1.1\r\n") ==
               {:error, :bad_magic}
    end
  end

  describe "field grammar (contract §2–§3)" do
    test "duplicate keys are a protocol error" do
      assert {:error, _reason} =
               Preamble.parse("RPSR/1\r\nclient-ip: 10.0.0.1\r\nclient-ip: 10.0.0.2\r\n\r\n")
    end

    test "unknown keys are ignored (forward compatibility)" do
      assert {:ok, fields, ""} =
               Preamble.parse("RPSR/1\r\nfuture-key: whatever 123\r\nclient-ip: 10.0.0.1\r\n\r\n")

      assert fields.client_ip == "10.0.0.1"
      assert fields.auth == nil
    end

    test "a line without the `key: value` shape is {:error, :bad_line}" do
      assert Preamble.parse("RPSR/1\r\nno-colon-here\r\n\r\n") == {:error, :bad_line}
    end

    test "an IPv6 client-ip is accepted" do
      assert {:ok, fields, ""} =
               Preamble.parse("RPSR/1\r\nclient-ip: 2001:db8::7\r\n\r\n")

      assert fields.client_ip == "2001:db8::7"
    end

    test "an unparseable client-ip is {:error, :bad_client_ip}" do
      assert Preamble.parse("RPSR/1\r\nclient-ip: not-an-address\r\n\r\n") ==
               {:error, :bad_client_ip}
    end

    test "client-port without client-ip is an error (contract §3)" do
      assert {:error, _reason} = Preamble.parse("RPSR/1\r\nclient-port: 4711\r\n\r\n")
    end

    test "an out-of-range client-port is an error" do
      assert {:error, _reason} =
               Preamble.parse("RPSR/1\r\nclient-ip: 10.0.0.1\r\nclient-port: 70000\r\n\r\n")

      assert {:error, _reason} =
               Preamble.parse("RPSR/1\r\nclient-ip: 10.0.0.1\r\nclient-port: 0\r\n\r\n")
    end

    test "an auth field without a scheme/value split is an error" do
      assert {:error, _reason} = Preamble.parse("RPSR/1\r\nauth: justonetoken\r\n\r\n")
    end

    test "a non-canonical client-port is an error (contract §2 grammar is digits-only)" do
      # `Integer.parse/1` alone accepts both of these. This parser is the
      # cross-repo gate, so admitting forms the grammar forbids is how two
      # conforming implementations end up disagreeing.
      for port <- ["+54321", "0080", "04", "4e3", "-1", "443x"] do
        assert {:error, _reason} =
                 Preamble.parse("RPSR/1\r\nclient-ip: 10.0.0.1\r\nclient-port: #{port}\r\n\r\n"),
               "expected #{inspect(port)} to be refused"
      end
    end

    test "a canonical client-port still parses" do
      assert {:ok, fields, ""} =
               Preamble.parse("RPSR/1\r\nclient-ip: 10.0.0.1\r\nclient-port: 443\r\n\r\n")

      assert fields.client_port == 443
    end
  end

  describe "absent auth is the caller's policy, not the parser's (D5)" do
    test "a preamble with only client attribution parses with auth: nil" do
      assert {:ok, fields, ""} =
               Preamble.parse("RPSR/1\r\nclient-ip: 192.0.2.9\r\nclient-port: 1\r\n\r\n")

      assert fields.auth == nil
      assert fields.client_ip == "192.0.2.9"
      assert fields.client_port == 1
    end
  end
end
