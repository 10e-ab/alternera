defmodule ReactiveProxy.RoutingRules.RulesCompiler do
  @moduledoc """
  Compiler that generates optimized pattern-matching based routing rules.

  This compiler generates multiple function clauses with pattern matching
  and guards instead of a single cond statement, resulting in much faster
  execution due to BEAM's optimized pattern matching.
  """

  require Logger

  def compile_rules(tenant_id, rules, opts \\ []) do
    version = Keyword.fetch!(opts, :version)
    include_source = Keyword.get(opts, :include_source, true)

    start_time = System.monotonic_time(:millisecond)

    try do
      module_name = module_name_for_tenant(tenant_id, version)
      source_code = generate_optimized_module(module_name, rules)

      case Code.compile_string(source_code, "#{module_name}.ex") do
        [{^module_name, bytecode}] ->
          compilation_time = System.monotonic_time(:millisecond) - start_time

          metadata = %{
            tenant_id: tenant_id,
            version: version,
            rules_count: length(rules),
            compilation_time_ms: compilation_time,
            compiled_at: DateTime.utc_now(),
            optimized: true
          }

          result = %{
            module_name: module_name,
            bytecode: bytecode,
            metadata: metadata
          }

          result =
            if include_source do
              Map.put(result, :source, source_code)
            else
              result
            end

          Logger.info(
            "Compiled optimized routing rules for tenant #{tenant_id} v#{version} in #{compilation_time}ms"
          )

          {:ok, result}

        [] ->
          {:error, "No modules generated during compilation"}

        _multiple ->
          {:error, "Multiple modules generated during compilation"}
      end
    rescue
      error ->
        Logger.error("Compilation failed for tenant #{tenant_id}: #{inspect(error)}")
        {:error, "Compilation error: #{inspect(error)}"}
    end
  end

  def module_name_for_tenant(tenant_id, version) do
    # Handle both binary UUIDs and string UUIDs
    tenant_id_string =
      case tenant_id do
        <<_::binary-16>> ->
          # Convert binary UUID to string
          Ecto.UUID.load!(tenant_id)

        str when is_binary(str) ->
          str
      end

    clean_tenant_id = String.replace(tenant_id_string, "-", "")
    Module.concat([ReactiveProxy.CompiledRules, :"Tenant#{clean_tenant_id}_v#{version}"])
  end

  defp generate_optimized_module(module_name, rules) do
    sorted_rules =
      rules
      |> Enum.filter(&(&1["enabled"] != false))
      |> Enum.sort_by(&(&1["priority"] || 100))

    # Group rules by host pattern for better optimization
    rules_by_host = group_rules_by_host(sorted_rules)

    """
    defmodule #{module_name} do
      @moduledoc \"\"\"
      Optimized compiled routing rules using pattern matching.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      Rules count: #{length(rules)}
      \"\"\"

      require Logger

      @rules_metadata #{inspect(extract_rules_metadata(rules), limit: :infinity)}

      def rules_metadata, do: @rules_metadata

      #{generate_pattern_match_functions(rules_by_host)}

      #{generate_evaluate_function()}

      #{generate_transformation_functions()}

      #{generate_helper_functions()}
    end
    """
  end

  defp group_rules_by_host(rules) do
    rules
    |> Enum.group_by(&(&1["host_pattern"] || "*"))
    |> Enum.sort_by(fn {pattern, _} ->
      # Sort specific hosts first, wildcards last
      case pattern do
        "*" -> 2
        ".*" -> 2
        _ -> 1
      end
    end)
  end

  defp generate_pattern_match_functions(rules_by_host) do
    # Generate the main match_rule function with pattern matching
    main_function = """
    @doc \"\"\"
    Matches incoming requests against compiled routing rules.
    Returns the first matching rule or nil if no match found.
    \"\"\"
    def match_rule(method, path, host, headers \\\\ %{}, scheme \\\\ "https")
    """

    # Generate function clauses for each host pattern group
    clauses =
      Enum.flat_map(rules_by_host, fn {host_pattern, rules} ->
        generate_host_pattern_clauses(host_pattern, rules)
      end)

    # Add the catch-all clause
    catch_all = """
    def match_rule(_method, _path, _host, _headers, _scheme), do: nil
    """

    main_function <> "\n" <> Enum.join(clauses, "\n") <> "\n" <> catch_all
  end

  defp generate_host_pattern_clauses(host_pattern, rules) do
    # Group rules by path pattern for even better optimization
    rules_by_path = group_rules_by_path(rules)

    Enum.flat_map(rules_by_path, fn {path_info, path_rules} ->
      generate_path_pattern_clauses(host_pattern, path_info, path_rules)
    end)
  end

  defp group_rules_by_path(rules) do
    rules
    |> Enum.group_by(fn rule ->
      conditions = rule["conditions"] || []
      path_condition = Enum.find(conditions, &(&1["type"] == "path"))

      case path_condition do
        %{"operator" => "starts_with", "pattern" => pattern} ->
          {:starts_with, pattern}

        %{"operator" => "equals", "pattern" => pattern} ->
          {:equals, pattern}

        _ ->
          {:any, nil}
      end
    end)
  end

  defp generate_path_pattern_clauses(host_pattern, {:starts_with, prefix}, rules) do
    # Generate optimized clauses for path prefix matching
    Enum.map(rules, fn rule ->
      {patterns, guards} = build_patterns_and_guards(rule, host_pattern)
      body = generate_rule_return(rule)

      # Use binary pattern matching for prefix - very fast!
      """
      def match_rule(#{patterns.method}, <<#{inspect(prefix)}::binary, _rest::binary>> = _path, #{patterns.host}, _headers, #{patterns.scheme})#{guards} do
        #{body}
      end
      """
    end)
  end

  defp generate_path_pattern_clauses(host_pattern, {:equals, exact_path}, rules) do
    # Generate clauses for exact path matching
    Enum.map(rules, fn rule ->
      {patterns, guards} = build_patterns_and_guards(rule, host_pattern)
      body = generate_rule_return(rule)

      """
      def match_rule(#{patterns.method}, #{inspect(exact_path)} = _path, #{patterns.host}, _headers, #{patterns.scheme})#{guards} do
        #{body}
      end
      """
    end)
  end

  defp generate_path_pattern_clauses(host_pattern, {:any, _}, rules) do
    # Generate clauses for rules without specific path patterns
    Enum.map(rules, fn rule ->
      {patterns, guards} = build_patterns_and_guards(rule, host_pattern)
      body = generate_rule_return(rule)

      """
      def match_rule(#{patterns.method}, _path, #{patterns.host}, _headers, #{patterns.scheme})#{guards} do
        #{body}
      end
      """
    end)
  end

  defp build_patterns_and_guards(rule, host_pattern) do
    conditions = rule["conditions"] || []

    # Extract method pattern - use exact value if specified, otherwise variable
    method_pattern =
      case Enum.find(conditions, &(&1["type"] == "method")) do
        %{"value" => method} -> inspect(method)
        _ -> "_method"
      end

    # Extract host pattern - use exact value if not wildcard, otherwise variable
    host_pattern_str =
      case host_pattern do
        "*" -> "_host"
        ".*" -> "_host"
        pattern when is_binary(pattern) -> inspect(pattern)
      end

    # Extract scheme pattern - use exact value if specified, otherwise variable
    scheme_pattern =
      case Enum.find(conditions, &(&1["type"] == "protocol")) do
        %{"value" => protocol} -> inspect(protocol)
        _ -> "_scheme"
      end

    # Build guards for remaining conditions that cannot be pattern matched
    # Exclude conditions we've already pattern matched
    remaining_conditions =
      conditions
      |> Enum.reject(&(&1["type"] == "method"))
      |> Enum.reject(&(&1["type"] == "protocol"))
      |> Enum.reject(&(&1["type"] == "path" && &1["operator"] in ["starts_with", "equals"]))

    guards =
      remaining_conditions
      |> Enum.map(&build_condition_guard/1)
      |> Enum.reject(&(&1 == "true"))

    # Format guard string - empty if no guards, otherwise "\n    when ..."
    guard_string =
      if Enum.empty?(guards) do
        ""
      else
        "\n    when " <> Enum.join(guards, " and ")
      end

    patterns = %{
      method: method_pattern,
      host: host_pattern_str,
      scheme: scheme_pattern
    }

    {patterns, guard_string}
  end

  defp build_condition_guard(%{"type" => "method", "value" => method}) do
    "method == #{inspect(method)}"
  end

  defp build_condition_guard(%{"type" => "path", "operator" => "contains", "pattern" => pattern}) do
    "String.contains?(path, #{inspect(pattern)})"
  end

  defp build_condition_guard(%{"type" => "path", "operator" => "ends_with", "pattern" => pattern}) do
    "String.ends_with?(path, #{inspect(pattern)})"
  end

  defp build_condition_guard(%{"type" => "protocol", "value" => protocol}) do
    "scheme == #{inspect(protocol)}"
  end

  defp build_condition_guard(%{"type" => "header_exists", "value" => header_name}) do
    "header_exists?(headers, #{inspect(header_name)})"
  end

  defp build_condition_guard(%{"type" => "header_equals", "name" => name, "value" => value}) do
    "get_header(headers, #{inspect(name)}) == #{inspect(value)}"
  end

  defp build_condition_guard(%{"type" => "query_param_exists", "value" => param_name}) do
    "query_param_exists?(path, #{inspect(param_name)})"
  end

  defp build_condition_guard(_), do: "true"

  defp generate_rule_return(rule) do
    """
    %{
      rule_id: #{inspect(rule["id"])},
      rule_name: #{inspect(rule["name"] || "")},
      priority: #{rule["priority"] || 100},
      continue: #{rule["continue"] == true},
      request_transformations: #{inspect(rule["request_transformations"] || [])},
      response_transformations: #{inspect(rule["response_transformations"] || [])},
      metadata: #{inspect(rule["metadata"] || %{})}
    }
    """
  end

  defp extract_rules_metadata(rules) do
    # Use string keys to avoid keyword list syntax ambiguity in inspect output
    Enum.map(rules, fn rule ->
      %{
        "id" => rule["id"],
        "name" => rule["name"],
        "host_pattern" => rule["host_pattern"],
        "priority" => rule["priority"] || 100,
        "enabled" => rule["enabled"] != false,
        "continue" => rule["continue"] == true,
        "metadata" => rule["metadata"] || %{}
      }
    end)
  end

  defp generate_evaluate_function do
    """
    @doc \"\"\"
    Evaluates a request against compiled routing rules.
    Returns the matching rule ID and transformed request.
    \"\"\"
    def evaluate(request) do
      method = request[:method] || "GET"
      path = request[:path] || "/"
      headers = request[:headers] || %{}
      scheme = request[:scheme] || "https"

      host = request[:host] || get_header(headers, "host") || "localhost"
      port = request[:port]

      host_with_port = if port do
        "\#{host}:\#{port}"
      else
        host
      end

      case match_rule(method, path, host_with_port, headers, scheme) do
        nil -> nil
        rule ->
          transformed_request = apply_transformations(request, rule)
          {rule.rule_id, transformed_request}
      end
    end
    """
  end

  defp generate_transformation_functions do
    """
    defp apply_transformations(request, rule) do
      Enum.reduce(rule.request_transformations, request, fn transformation, acc ->
        apply_single_transformation(acc, transformation)
      end)
    end

    defp apply_single_transformation(request, %{"type" => "rewrite_host", "target_host" => target_host}) do
      updated_request = case String.split(target_host, ":", parts: 2) do
        [host, port_str] ->
          port = String.to_integer(port_str)
          request
          |> Map.put(:host, host)
          |> Map.put(:port, port)
        [host] ->
          Map.put(request, :host, host)
      end

      scheme = updated_request[:scheme] || "http"
      host = updated_request[:host]
      port = updated_request[:port]
      path = updated_request[:path] || "/"
      query = updated_request[:query_string]

      final_scheme = if host in ["localhost", "127.0.0.1"] or String.ends_with?(host, ".local") do
        "http"
      else
        scheme
      end

      url = if port && port not in [80, 443] do
        "\#{final_scheme}://\#{host}:\#{port}\#{path}"
      else
        "\#{final_scheme}://\#{host}\#{path}"
      end

      final_url = if query && query != "" do
        "\#{url}?\#{query}"
      else
        url
      end

      Map.put(updated_request, :url, final_url)
    end

    defp apply_single_transformation(request, %{"type" => "headers"} = transformation) do
      headers = request[:headers] || %{}

      headers = headers
        |> Map.merge(transformation["add"] || %{})
        |> Map.merge(transformation["modify"] || %{})
        |> Map.drop(transformation["remove"] || [])

      Map.put(request, :headers, headers)
    end

    defp apply_single_transformation(request, %{"type" => "protocol", "target_protocol" => protocol}) do
      Map.put(request, :scheme, protocol)
    end

    defp apply_single_transformation(request, _), do: request
    """
  end

  defp generate_helper_functions do
    """
    # Helper functions for guards and conditions

    defp header_exists?(headers, name) do
      get_header(headers, name) != nil
    end

    defp get_header(headers, name) when is_list(headers) do
      name_lower = String.downcase(name)
      case Enum.find(headers, fn {key, _value} ->
        String.downcase(key) == name_lower
      end) do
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

    defp query_param_exists?(path, param_name) do
      case URI.parse(path) do
        %URI{query: nil} -> false
        %URI{query: query} ->
          case URI.decode_query(query) do
            %{^param_name => _value} -> true
            _ -> false
          end
      end
    end
    """
  end
end
