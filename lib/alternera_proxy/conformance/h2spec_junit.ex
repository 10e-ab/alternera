defmodule AlterneraProxy.Conformance.H2specJunit do
  @moduledoc """
  Parser for the JUnit XML h2spec (v2.6) writes with `-j`.

  h2spec emits one `<testsuite package="http2/6.5">` per spec section and
  one `<testcase package=… classname="<case title>">` per case, in spec
  order and WITHOUT a name/number attribute. Failed cases carry an
  `<error>` (or `<failure>`) child whose text is `"<expected>\\n<actual>"`;
  skipped cases carry `<skipped/>`.

  The id derived here — section package + 1-based ordinal within its
  suite, e.g. `http2/5.1/2` — is exactly the number h2spec prints on the
  console (`× 2: idle: Sends a DATA frame`), so ids are stable across runs
  and cross-reference the raw log.
  """

  @type case_result :: %{
          id: String.t(),
          section: String.t(),
          title: String.t(),
          status: :pass | :fail | :skip,
          detail: String.t() | nil,
          duration_ms: non_neg_integer() | nil
        }

  @doc "Parses the JUnit XML into a flat, spec-ordered list of cases."
  @spec parse(String.t()) :: [case_result()]
  def parse(xml) when is_binary(xml) do
    ~r/<testsuite\b([^>]*)>(.*?)<\/testsuite>/s
    |> Regex.scan(xml)
    |> Enum.flat_map(fn [_, suite_attrs, suite_inner] ->
      section = attr(suite_attrs, "package") || "?"

      ~r/<testcase\b([^>]*)>(.*?)<\/testcase>|<testcase\b([^>]*)\/>/s
      |> Regex.scan(suite_inner)
      |> Enum.map(fn
        [_, attrs, inner] -> {attrs, inner}
        [_, "", "", attrs] -> {attrs, ""}
      end)
      |> Enum.with_index(1)
      |> Enum.map(fn {{attrs, inner}, ordinal} ->
        %{
          id: "#{section}/#{ordinal}",
          section: section,
          title: attr(attrs, "classname") || "?",
          status: status(inner),
          detail: failure_detail(inner),
          duration_ms: duration_ms(attr(attrs, "time"))
        }
      end)
    end)
  end

  @doc "Counts by status."
  @spec summary([case_result()]) :: %{
          total: non_neg_integer(),
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          skipped: non_neg_integer()
        }
  def summary(cases) do
    %{
      total: length(cases),
      passed: Enum.count(cases, &(&1.status == :pass)),
      failed: Enum.count(cases, &(&1.status == :fail)),
      skipped: Enum.count(cases, &(&1.status == :skip))
    }
  end

  defp status(inner) do
    cond do
      inner =~ "<failure" -> :fail
      inner =~ "<error" -> :fail
      inner =~ "<skipped" -> :skip
      true -> :pass
    end
  end

  defp attr(attrs, key) do
    case Regex.run(~r/\b#{key}="([^"]*)"/, attrs) do
      [_, value] -> unescape(value)
      nil -> nil
    end
  end

  # "<expected lines>\n<actual>" → "expected … / … | got …" on one line.
  defp failure_detail(inner) do
    case Regex.run(~r/<(?:error|failure)[^>]*>(.*?)<\/(?:error|failure)>/s, inner) do
      [_, text] ->
        lines = text |> unescape() |> String.split("\n", trim: true)

        case Enum.split(lines, -1) do
          {expected, [actual]} when expected != [] ->
            "expected #{Enum.join(expected, " / ")} | got #{actual}"

          _ ->
            Enum.join(lines, " | ")
        end

      nil ->
        nil
    end
  end

  defp duration_ms(nil), do: nil

  defp duration_ms(seconds) do
    case Float.parse(seconds) do
      {s, _} -> round(s * 1000)
      :error -> nil
    end
  end

  defp unescape(s) do
    s
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&amp;", "&")
  end
end
