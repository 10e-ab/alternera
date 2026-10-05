defmodule ReactiveProxy.Pipelines.PipelineFromExchange do
  @moduledoc """
  The pipeline a recorded exchange suggests, for the editor to open on when
  the operator picks **Create Pipeline** on an exchange (the monitor's HTTP
  tab, Search). Nothing is created here; the pipeline exists once the
  operator saves it.

  The seed matches requests like the one recorded: its host as the host
  pattern (a plain host is an exact, case-insensitive match), and a method
  and a path condition. It has no steps: the operator adds the ones it
  should run.

  A pipeline acts on the request, so an exchange without a response (an
  aborted one, one still in flight) is as good a source as a completed one.
  Only the URL is needed.
  """

  alias ReactiveProxy.Pipelines.Pipeline

  @name_max 120

  @doc """
  The `Pipeline` struct to open the editor on, or `{:error, message}` when
  the exchange has no URL with a host to match on.
  """
  @spec seed(map(), String.t()) :: {:ok, Pipeline.t()} | {:error, String.t()}
  def seed(exchange, tenant_id) do
    case parse_url(Map.get(exchange, :url)) do
      {:ok, host, path} ->
        method = exchange |> Map.get(:method) |> to_string() |> String.upcase()

        {:ok,
         %Pipeline{
           tenant_id: tenant_id,
           source_exchange_id: Map.get(exchange, :id),
           name: name(method, host, path),
           host_pattern: host,
           priority: 100,
           enabled: true,
           continue: false,
           conditions: conditions(method, path),
           steps: []
         }}

      :error ->
        {:error, "That request has no URL with a host, so there is nothing to match on."}
    end
  end

  defp parse_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, path: path} when is_binary(host) and host != "" ->
        {:ok, String.downcase(host), if(path in [nil, ""], do: "/", else: path)}

      _ ->
        :error
    end
  end

  defp parse_url(_url), do: :error

  defp conditions("", path), do: [path_condition(path)]

  defp conditions(method, path),
    do: [%{"type" => "method", "value" => method}, path_condition(path)]

  defp path_condition(path), do: %{"type" => "path", "pattern" => path, "operator" => "equals"}

  defp name(method, host, path) do
    [method, host <> path]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
    |> String.slice(0, @name_max)
  end
end
