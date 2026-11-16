defmodule AlterneraProxy.Pipelines.Semver do
  @moduledoc """
  Release versions and the ranges that pick one, for API definition
  releases (`Pipelines.ApiDefinitionRelease`) and pipeline releases
  (`Pipelines.PipelineRelease.version`).

  A version is `MAJOR.MINOR.PATCH`, three numbers without leading zeros
  (`1.4.0`); there are no pre-release or build parts.

  A range is written as npm writes one, and reads as a lower bound it
  includes and an upper bound it does not:

  | Range            | Matches                |
  | ---------------- | ---------------------- |
  | `1.4.2`          | that version alone     |
  | `^1.4.2`, `^1.4` | `>= 1.4.2`, `< 2.0.0`  |
  | `^0.4.2`         | `>= 0.4.2`, `< 0.5.0`  |
  | `^0.0.3`         | `>= 0.0.3`, `< 0.0.4`  |
  | `~1.4.2`, `~1.4` | `>= 1.4.2`, `< 1.5.0`  |
  | `1`, `1.x`       | `>= 1.0.0`, `< 2.0.0`  |
  | `1.4`, `1.4.x`   | `>= 1.4.0`, `< 1.5.0`  |
  | `*`, `x`         | any version            |

  A range picks the highest version it matches (`best/2`).

  `draft` (and an empty value) is no range: a link that says it reads what
  is stored now, unreleased (`draft?/1`).
  """

  import Kernel, except: [to_string: 1]

  @type t :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  @type range :: {t(), t() | :infinity}

  @draft "draft"
  @number ~r/\A(0|[1-9][0-9]{0,8})\z/

  @doc "The word a link uses for the stored, unreleased revision."
  @spec draft() :: String.t()
  def draft, do: @draft

  @doc "Whether `value` asks for the stored revision: `draft`, empty or nil."
  @spec draft?(term()) :: boolean()
  def draft?(nil), do: true
  def draft?(value) when is_binary(value), do: String.trim(value) in ["", @draft]
  def draft?(_value), do: false

  @doc "Reads `MAJOR.MINOR.PATCH`: `{:ok, version}` or `{:error, message}`."
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(value) when is_binary(value) do
    with [major, minor, patch] <- String.split(String.trim(value), "."),
         {:ok, numbers} <- numbers([major, minor, patch]) do
      {:ok, List.to_tuple(numbers)}
    else
      _other -> {:error, "#{inspect(value)} is not a version like 1.4.0"}
    end
  end

  def parse(value), do: {:error, "#{inspect(value)} is not a version like 1.4.0"}

  @doc "Whether `value` is a version `parse/1` reads."
  @spec valid?(term()) :: boolean()
  def valid?(value), do: match?({:ok, _version}, parse(value))

  @doc "A version as text."
  @spec to_string(t()) :: String.t()
  def to_string({major, minor, patch}), do: "#{major}.#{minor}.#{patch}"

  @doc "Orders two versions as `Enum.sort/2` takes a module: `:lt`, `:eq` or `:gt`."
  @spec compare(t(), t()) :: :lt | :eq | :gt
  def compare(a, b) when a < b, do: :lt
  def compare(a, a), do: :eq
  def compare(_a, _b), do: :gt

  @doc """
  Reads a range (see the moduledoc): `{:ok, range}` or `{:error, message}`.
  `draft` is not a range; ask `draft?/1` first.
  """
  @spec parse_range(term()) :: {:ok, range()} | {:error, String.t()}
  def parse_range(value) when is_binary(value) do
    text = String.trim(value)

    case read_range(text) do
      {:ok, range} -> {:ok, range}
      :error -> {:error, "#{inspect(value)} is not a version range like ^1.4, ~1.4.2 or 1.x"}
    end
  end

  def parse_range(value),
    do: {:error, "#{inspect(value)} is not a version range like ^1.4, ~1.4.2 or 1.x"}

  @doc "Whether `value` is a range `parse_range/1` reads."
  @spec valid_range?(term()) :: boolean()
  def valid_range?(value), do: match?({:ok, _range}, parse_range(value))

  @doc "Whether `version` is inside `range`."
  @spec matches?(t(), range()) :: boolean()
  def matches?(version, {lower, :infinity}), do: version >= lower
  def matches?(version, {lower, upper}), do: version >= lower and version < upper

  @doc """
  The highest of `versions` (text) that `range` (text) matches: `{:ok,
  version}` as text, `:none`, or `{:error, message}` for a range that does
  not read. A version that does not read is skipped.
  """
  @spec best([String.t()], String.t()) :: {:ok, String.t()} | :none | {:error, String.t()}
  def best(versions, range_text) do
    with {:ok, range} <- parse_range(range_text) do
      versions
      |> Enum.flat_map(fn text ->
        case parse(text) do
          {:ok, version} -> if matches?(version, range), do: [{version, text}], else: []
          {:error, _message} -> []
        end
      end)
      |> Enum.max_by(&elem(&1, 0), fn -> nil end)
      |> case do
        nil -> :none
        {_version, text} -> {:ok, text}
      end
    end
  end

  @doc """
  The version after the highest of `versions` (text) with its `part`
  raised: `1.4.2` gives `2.0.0`, `1.5.0` or `1.4.3`. With none, `1.0.0`
  for a major or minor, `0.0.1` for a patch.
  """
  @spec next([String.t()], :major | :minor | :patch) :: String.t()
  def next(versions, part) do
    highest =
      versions
      |> Enum.flat_map(fn text ->
        case parse(text) do
          {:ok, version} -> [version]
          {:error, _message} -> []
        end
      end)
      |> Enum.max(fn -> nil end)

    case {highest, part} do
      {nil, :patch} -> "0.0.1"
      {nil, _part} -> "1.0.0"
      {{major, _minor, _patch}, :major} -> to_string({major + 1, 0, 0})
      {{major, minor, _patch}, :minor} -> to_string({major, minor + 1, 0})
      {{major, minor, patch}, :patch} -> to_string({major, minor, patch + 1})
    end
  end

  @doc """
  The range a new link suggests for `version`: `^1.4.0` follows its
  compatible releases (`^0.4.0` the 0.4 ones).
  """
  @spec caret(String.t()) :: String.t()
  def caret(version), do: "^" <> version

  @doc """
  The term a version (text) sorts by, for `Enum.sort_by/3`: versions in
  their order, one that does not read below every one that does.
  """
  @spec sort_key(term()) :: {0 | 1, t()}
  def sort_key(text) do
    case parse(text) do
      {:ok, version} -> {1, version}
      {:error, _message} -> {0, {0, 0, 0}}
    end
  end

  @doc "Sorts versions (text) highest first; one that does not read goes last."
  @spec sort_desc([String.t()]) :: [String.t()]
  def sort_desc(versions), do: Enum.sort_by(versions, &sort_key/1, :desc)

  # ---- Ranges ----------------------------------------------------------------

  defp read_range(text) when text in ["*", "x", "X"], do: {:ok, {{0, 0, 0}, :infinity}}
  defp read_range("^" <> rest), do: with_parts(rest, &caret_range/1)
  defp read_range("~" <> rest), do: with_parts(rest, &tilde_range/1)
  defp read_range(text), do: with_parts(text, &plain_range/1, true)

  # `1.4.x`: the numbers before the first wildcard, every part after it a
  # wildcard too. Only a plain range takes wildcards.
  defp with_parts(text, build, wildcards? \\ false) do
    all = String.split(text, ".")

    {parts, tail} =
      if wildcards?, do: Enum.split_while(all, &(not wildcard?(&1))), else: {all, []}

    with true <- parts != [] and length(all) <= 3,
         true <- Enum.all?(tail, &wildcard?/1),
         {:ok, numbers} <- numbers(parts) do
      {:ok, build.(numbers)}
    else
      _invalid -> :error
    end
  end

  defp wildcard?(part), do: part in ["x", "X", "*"]

  defp caret_range([major]), do: {{major, 0, 0}, {major + 1, 0, 0}}
  defp caret_range([0, minor]), do: {{0, minor, 0}, {0, minor + 1, 0}}
  defp caret_range([major, minor]), do: {{major, minor, 0}, {major + 1, 0, 0}}
  defp caret_range([0, 0, patch]), do: {{0, 0, patch}, {0, 0, patch + 1}}
  defp caret_range([0, minor, patch]), do: {{0, minor, patch}, {0, minor + 1, 0}}
  defp caret_range([major, minor, patch]), do: {{major, minor, patch}, {major + 1, 0, 0}}

  defp tilde_range([major]), do: {{major, 0, 0}, {major + 1, 0, 0}}
  defp tilde_range([major, minor]), do: {{major, minor, 0}, {major, minor + 1, 0}}
  defp tilde_range([major, minor, patch]), do: {{major, minor, patch}, {major, minor + 1, 0}}

  defp plain_range([major]), do: {{major, 0, 0}, {major + 1, 0, 0}}
  defp plain_range([major, minor]), do: {{major, minor, 0}, {major, minor + 1, 0}}
  defp plain_range([major, minor, patch]), do: {{major, minor, patch}, {major, minor, patch + 1}}

  defp numbers(parts) do
    Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
      if Regex.match?(@number, part),
        do: {:cont, {:ok, acc ++ [String.to_integer(part)]}},
        else: {:halt, :error}
    end)
  end
end
