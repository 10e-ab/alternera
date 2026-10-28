defmodule AlterneraProxy.Testing.Assertions.RequestUrlAssertion do
  @moduledoc """
  Asserts the URL of a request: in a pipeline test (spec 067), the URL
  the pipelines sent upstream, so a rewritten host or path is checked.

  Operators: `equals`, `contains`, `matches_regex`.

      %{"type" => "request_url", "operator" => "equals",
        "value" => "https://erp.example/main/PartCatalogSet"}
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  alias AlterneraProxy.RegexCache

  @impl true
  def evaluate(config, request, _response) do
    case Map.get(request || %{}, :url) do
      nil -> {:error, "nothing was sent upstream"}
      url -> check(Map.get(config, "operator", "equals"), url, Map.get(config, "value"))
    end
  end

  defp check("equals", url, expected),
    do: verdict(url == expected, url, "the URL is #{url}, expected #{expected}")

  defp check("contains", url, expected) when is_binary(expected),
    do:
      verdict(String.contains?(url, expected), url, "the URL #{url} does not contain #{expected}")

  defp check("matches_regex", url, expected) when is_binary(expected) do
    case Regex.compile(expected) do
      {:ok, regex} ->
        verdict(
          RegexCache.match_compiled?(regex, url),
          url,
          "the URL #{url} does not match #{expected}"
        )

      {:error, _reason} ->
        {:error, "#{inspect(expected)} is not a valid regular expression"}
    end
  end

  defp check(operator, _url, _expected), do: {:error, "Unknown operator: #{operator}"}

  defp verdict(true, url, _failure), do: {:ok, %{actual: url}}
  defp verdict(false, _url, failure), do: {:error, failure}

  @impl true
  def validate_config(%{"value" => value}) when is_binary(value), do: :ok
  def validate_config(_config), do: {:error, "value is required"}

  @impl true
  def supported_operators, do: ["equals", "contains", "matches_regex"]

  @impl true
  def type_label, do: "Request URL"

  @impl true
  def type_description, do: "Validates the URL the request was sent to"
end
