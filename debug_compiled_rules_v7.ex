defmodule Elixir.ReactiveProxy.CompiledRules.Tenant88db662ff514439ab1cc11c0c67085bb_v7 do
  @moduledoc """
  Compiled routing rules for optimized execution.
  Generated at: 2025-09-27T19:07:31.423460Z
  Rules count: 14
  Optimized: true
  """

  require Logger

  @rules_metadata [
    %{
      enabled: true,
      id: "991680b9-4050-4493-86c4-6e375da27af7",
      name: "antura-sapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "77c49703-63b2-4433-b144-b10d69ce69f7",
      name: "customer-papi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "28216c5b-c1d2-43de-bb20-05ad57869d1c",
      name: "dassault-sapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "c5bb1de7-6a56-4259-ba0c-ccb901dd017c",
      name: "translate-sapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "ff65c335-45f4-4eab-8587-7a4e6c6b6348",
      name: "erp-eapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "fbde03cc-d8bc-4017-97fe-984c28cda9c4",
      name: "erp-sapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "0a23de89-ec9a-4596-b515-7f9f7de46d76",
      name: "integration-tool-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "2f6e8d48-2267-4e26-a77e-669c5246c745",
      name: "jira-sapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "06c60f13-1360-485f-9e10-60aa822e6613",
      name: "mes-sapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "90b5e9af-59b4-4c90-a6cd-51dadc6f237b",
      name: "px-eapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "e48e4b06-a784-46a9-8813-24f004303159",
      name: "px-sapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "11eb138a-876f-49e0-9bde-1d675a58b318",
      name: "quarta3-cron-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "6e555e97-4548-4176-92d1-e5aa141b2233",
      name: "salesforce-eapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    },
    %{
      enabled: true,
      id: "74a5963c-7902-479f-82a6-174c251f8952",
      name: "salesforce-sapi-rule",
      priority: 100,
      continue: false,
      host_pattern: "mule.local:443"
    }
  ]

  def rules_metadata, do: @rules_metadata

  @doc """
  Matches incoming requests against compiled routing rules.
  Returns the first matching rule or nil if no match found.
  """
  def match_rule(method, path, host, headers, scheme \\ "https") do
    cond do
      # Rule: antura-sapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/antura-sapi/v1") ->
        %{
          rule_id: "991680b9-4050-4493-86c4-6e375da27af7",
          rule_name: "antura-sapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8123", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: customer-papi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/customer-papi/v1") ->
        %{
          rule_id: "77c49703-63b2-4433-b144-b10d69ce69f7",
          rule_name: "customer-papi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8120", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: dassault-sapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/dassault-sapi/v1") ->
        %{
          rule_id: "28216c5b-c1d2-43de-bb20-05ad57869d1c",
          rule_name: "dassault-sapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8113", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: translate-sapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/translate-sapi/v1") ->
        %{
          rule_id: "c5bb1de7-6a56-4259-ba0c-ccb901dd017c",
          rule_name: "translate-sapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8112", "type" => "rewrite_host"},
            %{"add" => %{}, "modify" => %{}, "remove" => [], "type" => "query"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: erp-eapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/erp-eapi/v1") ->
        %{
          rule_id: "ff65c335-45f4-4eab-8587-7a4e6c6b6348",
          rule_name: "erp-eapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8122", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: erp-sapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/erp-sapi/v1") ->
        %{
          rule_id: "fbde03cc-d8bc-4017-97fe-984c28cda9c4",
          rule_name: "erp-sapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8110", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: integration-tool-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/integration-tool/v1") ->
        %{
          rule_id: "0a23de89-ec9a-4596-b515-7f9f7de46d76",
          rule_name: "integration-tool-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8114", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: jira-sapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/jira-sapi/v1") ->
        %{
          rule_id: "2f6e8d48-2267-4e26-a77e-669c5246c745",
          rule_name: "jira-sapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8115", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: mes-sapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/mes-sapi/v1") ->
        %{
          rule_id: "06c60f13-1360-485f-9e10-60aa822e6613",
          rule_name: "mes-sapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8117", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: px-eapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/px-eapi/v1") ->
        %{
          rule_id: "90b5e9af-59b4-4c90-a6cd-51dadc6f237b",
          rule_name: "px-eapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8116", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: px-sapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/px-sapi/v1") ->
        %{
          rule_id: "e48e4b06-a784-46a9-8813-24f004303159",
          rule_name: "px-sapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8121", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: quarta3-cron-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/quarta3-cron/v1") ->
        %{
          rule_id: "11eb138a-876f-49e0-9bde-1d675a58b318",
          rule_name: "quarta3-cron-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8111", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: salesforce-eapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/salesforce-eapi/v1") ->
        %{
          rule_id: "6e555e97-4548-4176-92d1-e5aa141b2233",
          rule_name: "salesforce-eapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8119", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      # Rule: salesforce-sapi-rule
      host_matches?(host, "mule.local:443") and String.starts_with?(path, "/salesforce-sapi/v1") ->
        %{
          rule_id: "74a5963c-7902-479f-82a6-174c251f8952",
          rule_name: "salesforce-sapi-rule",
          priority: 100,
          continue: false,
          request_transformations: [
            %{"target_host" => "localhost:8118", "type" => "rewrite_host"}
          ],
          response_transformations: [],
          metadata: %{}
        }

      true ->
        nil
    end
  end

  @doc """
  Evaluates a request against compiled routing rules.
  Returns the matching rule ID and transformed request.
  """
  def evaluate(request) do
    method = request[:method] || "GET"
    path = request[:path] || "/"
    headers = request[:headers] || %{}
    scheme = request[:scheme] || "https"

    # Get host from request or headers
    host = request[:host] || get_header(headers, "host") || "localhost"
    port = request[:port]

    # Add host:port to the request for matching
    host_with_port =
      if port && port != 80 && port != 443 do
        "\#{host}:\#{port}"
      else
        host
      end

    case match_rule(method, path, host_with_port, headers, scheme) do
      nil ->
        nil

      rule ->
        transformed_request = apply_transformations(request, rule)
        {rule.rule_id, transformed_request}
    end
  end

  defp apply_transformations(request, rule) do
    Enum.reduce(rule.request_transformations, request, fn transformation, acc ->
      apply_single_transformation(acc, transformation)
    end)
  end

  defp apply_single_transformation(request, %{
         "type" => "rewrite_host",
         "target_host" => target_host
       }) do
    # Parse host and port from target_host
    case String.split(target_host, ":", parts: 2) do
      [host, port_str] ->
        port = String.to_integer(port_str)

        request
        |> Map.put(:host, host)
        |> Map.put(:port, port)

      [host] ->
        # No port specified, keep existing port
        Map.put(request, :host, host)
    end
  end

  defp apply_single_transformation(request, %{"type" => "rewrite"} = transformation) do
    request
    |> maybe_update(:path, transformation["new_path"])
    |> maybe_update(:host, transformation["new_host"])
  end

  defp apply_single_transformation(request, %{"type" => "headers"} = transformation) do
    headers = request[:headers] || %{}

    headers =
      headers
      |> add_headers(transformation["add"] || %{})
      |> modify_headers(transformation["modify"] || %{})
      |> remove_headers(transformation["remove"] || [])

    Map.put(request, :headers, headers)
  end

  defp apply_single_transformation(request, %{"type" => "protocol", "target_protocol" => protocol}) do
    Map.put(request, :scheme, protocol)
  end

  defp apply_single_transformation(request, _transformation) do
    request
  end

  defp maybe_update(map, _key, nil), do: map
  defp maybe_update(map, key, value), do: Map.put(map, key, value)

  defp add_headers(headers, additions) do
    Map.merge(headers, additions)
  end

  defp modify_headers(headers, modifications) do
    Map.merge(headers, modifications)
  end

  defp remove_headers(headers, removals) do
    Map.drop(headers, removals)
  end

  # Helper functions for condition evaluation

  defp host_matches?(host, pattern) when pattern == "*" or pattern == ".*", do: true

  defp host_matches?(host, pattern) do
    # Simple string comparison for exact matches (including port)
    host == pattern
  end

  defp get_header(headers, name) when is_list(headers) do
    name_lower = String.downcase(name)

    case Enum.find(headers, fn {key, _value} -> String.downcase(key) == name_lower end) do
      {_key, value} -> value
      nil -> nil
    end
  end

  defp get_header(headers, name) when is_map(headers) do
    name_lower = String.downcase(name)

    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == name_lower, do: value
    end)
  end

  defp get_header(_headers, _name), do: nil

  defp header_exists?(headers, name) do
    get_header(headers, name) != nil
  end

  defp header_contains?(headers, name, substring) do
    case get_header(headers, name) do
      nil -> false
      value -> String.contains?(value, substring)
    end
  end

  defp query_param_exists?(path, param_name) do
    get_query_param(path, param_name) != nil
  end

  defp get_query_param(path, param_name) do
    case URI.parse(path) do
      %URI{query: nil} ->
        nil

      %URI{query: query} ->
        case URI.decode_query(query) do
          %{^param_name => value} -> value
          _ -> nil
        end
    end
  end
end
