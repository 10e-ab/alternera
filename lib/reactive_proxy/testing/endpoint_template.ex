defmodule ReactiveProxy.Testing.EndpointTemplate do
  @moduledoc """
  Heuristic endpoint templates derived from a mock's URL.

  `/person/1` and `/person/2` are usually the same endpoint. The staleness
  checker uses these templates to let sibling-id traffic feed a mock's drift
  evidence without asking users to declare wildcards. A path segment is
  promoted to a variable purely on its value shape (feature 032, contract §2):
  all digits, a UUID, or length ≥ 8 with more than 2 digits — unless a veto
  applies. Vetoes keep the first segment, segments adjacent to a preceding
  variable, and denylisted shapes (`api`, `v2`, `1.2`, ISO dates) literal.

  Templates are value objects — derived per check, never persisted — so
  heuristic improvements apply to existing mocks immediately.
  """

  import Kernel, except: [match?: 2]

  defstruct segments: [], scheme: nil, host: nil, port: nil

  @type segment :: {:literal, String.t()} | :var
  @type t :: %__MODULE__{
          segments: [segment()],
          scheme: String.t(),
          host: String.t(),
          port: pos_integer() | nil
        }

  @uuid ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
  @all_digits ~r/^\d+$/
  # Denylisted shapes that stay literal even when their value shape qualifies.
  @veto_patterns [~r/^api$/, ~r/^v\d+$/, ~r/^\d+\.\d+$/, ~r/^20\d\d-\d\d-\d\d$/]

  @doc """
  Derives a template from a URL. Returns `nil` for URLs without a host
  (relative or unparseable URLs cannot be templated safely).
  """
  @spec derive(String.t()) :: t() | nil
  def derive(url) when is_binary(url) do
    uri = URI.parse(url)

    if is_binary(uri.host) and uri.host != "" do
      raw_segments = split_path(uri.path)

      {segments, _} =
        raw_segments
        |> Enum.with_index()
        |> Enum.map_reduce(:literal, fn {segment, index}, prev ->
          kind = classify_segment(segment, index, prev)
          {if(kind == :var, do: :var, else: {:literal, segment}), kind}
        end)

      %__MODULE__{
        segments: segments,
        scheme: uri.scheme,
        host: String.downcase(uri.host),
        port: normalize_port(uri.scheme, uri.port)
      }
    else
      nil
    end
  end

  def derive(_), do: nil

  @doc "Whether the template promoted at least one segment to a variable."
  @spec has_variables?(t()) :: boolean()
  def has_variables?(%__MODULE__{segments: segments}), do: :var in segments

  @doc """
  Whether a URL matches the template: scheme, host and normalized port must be
  equal, segment counts must be equal, literal segments must be equal, and a
  variable segment matches any single non-empty segment. Query strings and
  fragments on the URL are ignored.
  """
  @spec match?(t(), String.t()) :: boolean()
  def match?(%__MODULE__{} = template, url) when is_binary(url) do
    uri = URI.parse(url)

    is_binary(uri.host) and uri.host != "" and
      uri.scheme == template.scheme and
      String.downcase(uri.host) == template.host and
      normalize_port(uri.scheme, uri.port) == template.port and
      segments_match?(template.segments, split_path(uri.path))
  end

  def match?(_template, _url), do: false

  @doc """
  The constant URL prefix up to the first variable segment, for DB-side LIKE
  narrowing (the caller escapes and appends `%`). A template without variables
  keeps the full URL as its prefix.
  """
  @spec db_prefix(t()) :: String.t()
  def db_prefix(%__MODULE__{} = template) do
    literal_prefix =
      Enum.take_while(template.segments, fn
        {:literal, _} -> true
        :var -> false
      end)

    path = Enum.map_join(literal_prefix, fn {:literal, segment} -> "/" <> segment end)

    # A variable segment follows the literal run, so the prefix ends at the
    # separating slash; a fully-literal template keeps the exact URL.
    path = if has_variables?(template), do: path <> "/", else: path

    base(template) <> path
  end

  defp base(%__MODULE__{scheme: scheme, host: host, port: nil}), do: "#{scheme}://#{host}"

  defp base(%__MODULE__{scheme: scheme, host: host, port: port}),
    do: "#{scheme}://#{host}:#{port}"

  defp split_path(nil), do: []
  defp split_path(path), do: String.split(path, "/", trim: true)

  defp segments_match?(template_segments, url_segments) do
    length(template_segments) == length(url_segments) and
      template_segments
      |> Enum.zip(url_segments)
      |> Enum.all?(fn
        {{:literal, expected}, actual} -> expected == actual
        {:var, actual} -> actual != ""
      end)
  end

  # The first segment and segments adjacent to a preceding variable are always
  # literal; then the denylist; then value-shape promotion.
  defp classify_segment(_segment, 0, _prev), do: :literal
  defp classify_segment(_segment, _index, :var), do: :literal

  defp classify_segment(segment, _index, _prev) do
    cond do
      Enum.any?(@veto_patterns, &Regex.match?(&1, segment)) -> :literal
      variable_shape?(segment) -> :var
      true -> :literal
    end
  end

  defp variable_shape?(segment) do
    Regex.match?(@all_digits, segment) or
      Regex.match?(@uuid, segment) or
      mixed_token?(segment)
  end

  # Speedscale/Speculator's "mixed" rule: hashes and opaque tokens are long
  # and digit-heavy.
  defp mixed_token?(segment) do
    String.length(segment) >= 8 and count_digits(segment) > 2
  end

  defp count_digits(segment) do
    segment |> String.to_charlist() |> Enum.count(&(&1 in ?0..?9))
  end

  defp normalize_port("http", 80), do: nil
  defp normalize_port("https", 443), do: nil
  defp normalize_port(_scheme, port), do: port
end
