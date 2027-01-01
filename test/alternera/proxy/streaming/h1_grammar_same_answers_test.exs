defmodule Alternera.Proxy.Streaming.H1GrammarSameAnswersTest do
  @moduledoc """
  The request-head checks read several bytes a step, and the everyday
  authority without `URI.parse/1`. What a door accepts, and what it reads out
  of it, must be what the plain forms say: here each fast form is held to a
  byte-by-byte one (`Plain` below) on every single byte at every offset, on a
  table of hostile heads, and on random texts made of the bytes that matter.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Alternera.Proxy.Streaming.{H1Grammar, Http1Head}

  @tchar ~c"!#$%&'*+-.^_`|~" ++
           Enum.to_list(?0..?9) ++ Enum.to_list(?a..?z) ++ Enum.to_list(?A..?Z)

  # The bytes a check turns on, and some it does not.
  @bytes [0, 9, 10, 13, 31, 32, 126, 127, 128, 255] ++ ~c"aZ09-._~:/?#@[]\\,;=!\"%"

  # The plain forms.

  defp plain_token?(text),
    do: text != "" and Enum.all?(:binary.bin_to_list(text), &(&1 in @tchar))

  defp plain_control?(text),
    do: Enum.any?(:binary.bin_to_list(text), &((&1 < 0x20 and &1 != 0x09) or &1 == 0x7F))

  defp plain_visible?(text),
    do: Enum.all?(:binary.bin_to_list(text), &(&1 in 0x21..0x7E))

  defp plain_invalid_line?(line) do
    case :binary.split(line, ":") do
      [_no_colon] -> true
      [name, value] -> not plain_token?(name) or plain_control?(value)
    end
  end

  defp plain_header(line) do
    case :binary.split(line, ":") do
      [name, value] ->
        name = H1Grammar.trim_ows(name)
        [{name, String.downcase(name), H1Grammar.trim_ows(value)}]

      _no_colon ->
        []
    end
  end

  defp plain_host_field?(host) do
    host != "" and
      Enum.all?(:binary.bin_to_list(host), &(&1 in 0x21..0x7E and &1 not in ~c"@/\\?#,")) and
      H1Grammar.valid_authority_port?(host)
  end

  # The authority of an absolute-form target, its port held to the port rule.
  defp plain_target_port?(rest) do
    [authority | _] = :binary.split(rest, ["/", "?", "#"])

    authority
    |> :binary.split("@", [:global])
    |> List.last()
    |> H1Grammar.valid_authority_port?()
  end

  defp assert_same(text) do
    assert H1Grammar.token?(text) == plain_token?(text), "token? #{inspect(text)}"
    assert H1Grammar.control_char?(text) == plain_control?(text), "control #{inspect(text)}"
    assert H1Grammar.visible_ascii?(text) == plain_visible?(text), "visible #{inspect(text)}"

    assert H1Grammar.valid_host_field?(text) == plain_host_field?(text),
           "host field #{inspect(text)}"

    assert_same_line(text)
    assert_same_authority(text)
  end

  defp assert_same_line(line) do
    assert Http1Head.invalid_field_line?(line) == plain_invalid_line?(line),
           "invalid line #{inspect(line)}"

    plain = plain_header(line)

    assert Http1Head.parse_header_lines([line]) ==
             for({_, lower, value} <- plain, do: {lower, value}),
           "line #{inspect(line)}"

    assert {_headers, spelling} = Http1Head.parse_header_lines_with_case([line])
    assert spelling == for({name, lower, _} <- plain, into: %{}, do: {lower, name})
  end

  # What the fast form reads is what `URI.parse/1` reads, and only from an
  # authority whose port passes; what it leaves alone goes to the full check.
  defp assert_same_authority(text) do
    case H1Grammar.plain_authority(text) do
      {:ok, host, port, rest} ->
        assert plain_target_port?(text), "port #{inspect(text)}"

        for {scheme, default} <- [{"http://", 80}, {"https://", 443}] do
          uri = URI.parse(scheme <> text)
          assert {uri.host, uri.port} == {host, port || default}, "#{scheme}#{inspect(text)}"
          assert uri.userinfo == nil
        end

        assert rest == "" or :binary.first(rest) in ~c"/?#"
        assert String.starts_with?(text, host) and String.ends_with?(text, rest)

      :error ->
        :ok
    end
  end

  test "every byte, at every offset of the steps" do
    for size <- 0..18, at <- 0..size, byte <- 0..255 do
      for fill <- [?a, ?0] do
        before = :binary.copy(<<fill>>, at)
        text = <<before::binary, byte, :binary.copy(<<fill>>, size - at)::binary>>

        assert H1Grammar.token?(text) == plain_token?(text)
        assert H1Grammar.control_char?(text) == plain_control?(text)
        assert H1Grammar.visible_ascii?(text) == plain_visible?(text)
        assert H1Grammar.valid_host_field?(text) == plain_host_field?(text)

        # In the name, and in the value.
        assert_same_line(text <> ": v")
        assert_same_line("Name: " <> text)
      end
    end
  end

  test "field lines and authorities two hops read differently" do
    for text <- [
          "",
          ":",
          ": v",
          "Name",
          "Name:",
          "Name:v",
          "Name : v",
          "\tName: v",
          " folded: v",
          "Content-Length : 34",
          "Te\nst: test",
          "a:b\0",
          "Header\x85: v",
          "X: a\rb",
          "X: a\tb",
          "X: caf\xC3\xA9",
          "X: a:b:c",
          "h",
          "h:",
          "h:/x",
          "Api.Example:/x",
          "h:80",
          "h:0",
          "h:00080",
          "h:000080",
          "h:65535",
          "h:65536",
          "h:99999",
          "h:80abc",
          "h:80:x",
          "h:+80",
          "h:-1",
          "h: 80",
          ":80",
          "h/path",
          "h:80/path",
          "h:80?q",
          "h#f",
          "h?@evil:80",
          "h:80@evil",
          "user@h:80",
          "user:80@h",
          "h\\evil",
          "h,evil",
          "h%2eevil",
          "H.Example:8080/X",
          "a_b-c.d:1/",
          "[::1]",
          "[::1]:80",
          "[::1]x",
          "::1",
          "h\0",
          "h\n:80",
          "h:80\n",
          "h\xC3\xA9"
        ] do
      assert_same(text)
    end
  end

  test "an everyday authority is read without the full check" do
    assert H1Grammar.plain_authority("Api.example:8080/x?y") == {:ok, "Api.example", 8080, "/x?y"}
    assert H1Grammar.plain_authority("127.0.0.1") == {:ok, "127.0.0.1", nil, ""}
    assert H1Grammar.plain_authority("h:/x") == {:ok, "h", nil, "/x"}
    assert H1Grammar.plain_authority("h:?q") == {:ok, "h", nil, "?q"}
    assert H1Grammar.plain_authority("user@h/") == :error
    assert H1Grammar.plain_authority("[::1]:80") == :error
  end

  property "random texts of the bytes that matter" do
    check all(
            text <- binary_of(@bytes),
            max_runs: 2_000
          ) do
      assert_same(text)
      assert_same_line("Name:" <> text)
      assert_same_authority("h.example:80" <> text)
      assert_same_authority("h" <> text)
    end
  end

  property "random bytes" do
    check(all(text <- binary(max_length: 40), max_runs: 1_000), do: assert_same(text))
  end

  defp binary_of(bytes) do
    gen(all(list <- list_of(member_of(bytes), max_length: 24)), do: :binary.list_to_bin(list))
  end
end
