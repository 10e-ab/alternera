defmodule ReactiveProxy.RoutingRules.Compiler do
  @moduledoc """
  Compiles routing rules into optimized Elixir modules with pattern-matching functions.

  This module generates Elixir code from routing rules and compiles it to BEAM bytecode
  for fast execution. The generated modules use pattern matching and guard clauses
  for optimal performance.

  ## Generated Module Structure

  Each compiled module contains:
  - `match_rule/3` - Main pattern matching function for rules
  - `apply_transformations/4` - Applies request/response transformations
  - Module metadata and version information

  ## Example Generated Code

      defmodule ReactiveProxy.CompiledRules.Tenant12345_v42 do
        def match_rule(method, path, headers) do
          case {method, path} do
            {"GET", path} when path =~ ~r/^\/api/ ->
              %{rule_id: "rule1", transformations: [...]}
            _ ->
              nil
          end
        end
      end
  """

  require Logger
  alias ReactiveProxy.RoutingRules.{RoutingRule, Condition, Transformation}

  @doc """
  Compiles routing rules for a tenant into a BEAM module.

  ## Options
  - `:version` - Version number for the compiled module (required)
  - `:include_source` - Whether to include source code in output (default: true)
  - `:optimize` - Enable optimizations (default: true)

  ## Returns
  - `{:ok, %{module_name: atom, bytecode: binary, source: string, metadata: map}}`
  - `{:error, reason}`
  """
  @spec compile_rules(binary(), [map()], keyword()) ::
          {:ok, %{module_name: atom(), bytecode: binary(), source: String.t(), metadata: map()}}
          | {:error, term()}
  def compile_rules(tenant_id, rules, opts \\ []) do
    version = Keyword.fetch!(opts, :version)
    include_source = Keyword.get(opts, :include_source, true)
    optimize = Keyword.get(opts, :optimize, true)

    start_time = System.monotonic_time(:millisecond)

    try do
      # Generate module name
      module_name = module_name_for_tenant(tenant_id, version)

      # Generate source code
      source_code = generate_module_source(module_name, rules, optimize)

      # Compile to bytecode
      case Code.compile_string(source_code, "#{module_name}.ex") do
        [{^module_name, bytecode}] ->
          compilation_time = System.monotonic_time(:millisecond) - start_time

          metadata = %{
            tenant_id: tenant_id,
            version: version,
            rules_count: length(rules),
            compilation_time_ms: compilation_time,
            compiled_at: DateTime.utc_now(),
            optimized: optimize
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
            "Successfully compiled routing rules for tenant #{tenant_id}, version #{version} in #{compilation_time}ms"
          )

          {:ok, result}

        [] ->
          Logger.error("Compilation failed: no modules generated for tenant #{tenant_id}")
          {:error, "No modules generated during compilation"}

        multiple ->
          Logger.error(
            "Compilation failed: multiple modules generated for tenant #{tenant_id}: #{inspect(multiple)}"
          )

          {:error, "Multiple modules generated during compilation"}
      end
    rescue
      error ->
        Logger.error("Compilation failed for tenant #{tenant_id}: #{inspect(error)}")
        Logger.error("Stack trace: #{Exception.format_stacktrace(__STACKTRACE__)}")
        {:error, "Compilation error: #{inspect(error)}"}
    catch
      :exit, reason ->
        Logger.error("Compilation process exited for tenant #{tenant_id}: #{inspect(reason)}")
        {:error, "Compilation process exited: #{inspect(reason)}"}

      :throw, reason ->
        Logger.error("Compilation threw error for tenant #{tenant_id}: #{inspect(reason)}")
        {:error, "Compilation threw error: #{inspect(reason)}"}
    end
  end

  @doc """
  Generates the module name for a tenant and version.
  """
  @spec module_name_for_tenant(binary(), integer()) :: atom()
  def module_name_for_tenant(tenant_id, version) do
    # Remove hyphens from UUID and create valid module name
    clean_tenant_id = String.replace(tenant_id, "-", "")
    Module.concat([ReactiveProxy.CompiledRules, :"Tenant#{clean_tenant_id}_v#{version}"])
  end

  @doc """
  Generates a hash of routing rules for change detection.
  """
  @spec hash_rules([map()]) :: String.t()
  def hash_rules(rules) do
    rules
    |> Enum.sort_by(& &1["id"])
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # Private functions

  defp generate_module_source(module_name, rules, optimize) do
    sorted_rules = Enum.sort_by(rules, &(&1["priority"] || 100))

    """
    defmodule #{module_name} do
      @moduledoc \"\"\"
      Compiled routing rules for optimized execution.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      Rules count: #{length(rules)}
      Optimized: #{optimize}
      \"\"\"

      require Logger

      @rules_metadata #{inspect(extract_rules_metadata(rules))}

      def rules_metadata, do: @rules_metadata

      #{generate_match_rule_function(sorted_rules, optimize)}

      #{generate_helper_functions()}
    end
    """
  end

  defp extract_rules_metadata(rules) do
    Enum.map(rules, fn rule ->
      %{
        id: rule["id"],
        name: rule["name"],
        host_pattern: rule["host_pattern"],
        priority: rule["priority"] || 100,
        enabled: rule["enabled"] != false,
        continue: rule["continue"] == true
      }
    end)
  end

  defp generate_match_rule_function(rules, optimize) do
    enabled_rules = Enum.filter(rules, &(&1["enabled"] != false))

    if optimize do
      generate_optimized_match_function(enabled_rules)
    else
      generate_simple_match_function(enabled_rules)
    end
  end

  defp generate_optimized_match_function(rules) do
    # For now, just use the simple function - optimization can be added later
    generate_simple_match_function(rules)
  end

  defp generate_simple_match_function(rules) do
    # For now, use a single function with cond for reliability
    # Pattern matching optimization can be added once we fix the compilation issues
    rule_clauses = Enum.map_join(rules, "\n", &generate_simple_rule_clause/1)

    """
      @doc \"\"\"
      Matches incoming requests against compiled routing rules.
      Returns the first matching rule or nil if no match found.
      \"\"\"
      def match_rule(method, path, host, headers, scheme \\\\ "https") do
        cond do
    #{rule_clauses}
          true ->
            nil
        end
      end

      @doc \"\"\"
      Evaluates a request against compiled routing rules.
      Returns the matching rule ID and transformed request.
      \"\"\"
      def evaluate(request) do
        method = request[:method] || "GET"
        path = request[:path] || "/"
        headers = request[:headers] || %{}
        scheme = request[:scheme] || "https"

        # Get host from request or headers
        host = request[:host] || get_header(headers, "host") || "localhost"
        port = request[:port]

        # Add host:port to the request for matching
        # Always include port if specified to match patterns like "mule.local:443"
        host_with_port = if port do
          host <> ":" <> Integer.to_string(port)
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

      defp apply_single_transformation(request, %{"type" => "rewrite_host", "target_host" => target_host}) do
        # Parse host and port from target_host
        updated_request = case String.split(target_host, ":", parts: 2) do
          [host, port_str] ->
            port = String.to_integer(port_str)
            request
            |> Map.put(:host, host)
            |> Map.put(:port, port)
          [host] ->
            # No port specified, keep existing port
            Map.put(request, :host, host)
        end

        # Build the new URL
        scheme = updated_request[:scheme] || "http"
        host = updated_request[:host]
        port = updated_request[:port]
        path = updated_request[:path] || "/"
        query = updated_request[:query_string]

        # Determine if we should use http or https based on common patterns
        final_scheme = if host in ["localhost", "127.0.0.1"] or String.ends_with?(host, ".local") do
          "http"
        else
          scheme
        end

        # Build URL with port if not default
        url = if port && port not in [80, 443] do
          final_scheme <> "://" <> host <> ":" <> Integer.to_string(port) <> path
        else
          final_scheme <> "://" <> host <> path
        end

        # Add query string if present
        final_url = if query && query != "" do
          url <> "?" <> query
        else
          url
        end

        Map.put(updated_request, :url, final_url)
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
    """
  end

  defp group_rules_by_host_pattern(rules) do
    rules
    |> Enum.group_by(&(&1["host_pattern"] || ".*"))
    |> Enum.sort_by(fn {pattern, _rules} -> pattern end)
  end

  defp generate_simple_rule_clause(rule) do
    rule_id = rule["id"]
    host_pattern = rule["host_pattern"] || ".*"
    conditions = rule["conditions"] || []
    request_transformations = rule["request_transformations"] || []
    response_transformations = rule["response_transformations"] || []
    continue = rule["continue"] == true

    # Generate condition checks
    condition_checks = generate_condition_checks(host_pattern, conditions)

    """
          # Rule: #{rule["name"] || rule_id}
          #{condition_checks} ->
            %{
              rule_id: "#{rule_id}",
              rule_name: "#{rule["name"] || ""}",
              priority: #{rule["priority"] || 100},
              continue: #{continue},
              request_transformations: #{inspect(request_transformations)},
              response_transformations: #{inspect(response_transformations)},
              metadata: #{inspect(rule["metadata"] || %{})}
            }
    """
  end

  defp generate_condition_checks(host_pattern, conditions) do
    host_check = "host_matches?(host, \"#{host_pattern}\")"

    condition_checks = Enum.map(conditions, &generate_single_condition_check/1)

    all_checks = [host_check | condition_checks]
    Enum.join(all_checks, " and ")
  end

  defp generate_pattern_match_clause(rule) do
    rule_id = rule["id"]
    host_pattern = rule["host_pattern"] || ".*"
    conditions = rule["conditions"] || []
    request_transformations = rule["request_transformations"] || []
    response_transformations = rule["response_transformations"] || []
    continue = rule["continue"] == true

    # Build guards for the function clause
    guards = build_pattern_guards(host_pattern, conditions)

    # Generate the function with pattern matching and guards
    """
      def match_rule(method, path, host, headers, scheme) when #{guards} do
        if host_matches?(host, "#{host_pattern}") do
          %{
            rule_id: "#{rule_id}",
            rule_name: "#{rule["name"] || ""}",
            priority: #{rule["priority"] || 100},
            continue: #{continue},
            request_transformations: #{inspect(request_transformations)},
            response_transformations: #{inspect(response_transformations)},
            metadata: #{inspect(rule["metadata"] || %{})}
          }
        else
          nil
        end
      end
    """
  end

  defp build_pattern_guards(_host_pattern, conditions) do
    # Build guards for conditions only (host check is done in function body)
    condition_guards = Enum.map(conditions, &build_condition_guard/1)

    if Enum.empty?(condition_guards) do
      "true"
    else
      Enum.join(condition_guards, " and ")
    end
  end

  defp build_condition_guard(%{"type" => "method", "value" => method}) do
    "method == \"#{method}\""
  end

  defp build_condition_guard(%{
         "type" => "path",
         "operator" => "starts_with",
         "pattern" => pattern
       }) do
    # Use binary pattern matching for starts_with - much faster!
    escaped_pattern = escape_string(pattern)
    "match?(<<\"#{escaped_pattern}\", _::binary>>, path)"
  end

  defp build_condition_guard(%{"type" => "path", "operator" => "equals", "pattern" => pattern}) do
    "path == \"#{pattern}\""
  end

  defp build_condition_guard(%{"type" => "path", "operator" => "ends_with", "pattern" => pattern}) do
    # For ends_with we need to use a function call
    "String.ends_with?(path, \"#{pattern}\")"
  end

  defp build_condition_guard(%{"type" => "path", "operator" => "contains", "pattern" => pattern}) do
    "String.contains?(path, \"#{pattern}\")"
  end

  defp build_condition_guard(%{"type" => "protocol", "value" => protocol}) do
    "scheme == \"#{protocol}\""
  end

  defp build_condition_guard(_condition) do
    # Unknown condition type - always match
    "true"
  end

  defp escape_string(str) do
    str
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  defp generate_rule_clause(rule) do
    rule_id = rule["id"]
    host_pattern = rule["host_pattern"] || ".*"
    conditions = rule["conditions"] || []
    request_transformations = rule["request_transformations"] || []
    response_transformations = rule["response_transformations"] || []
    continue = rule["continue"] == true

    condition_checks = generate_condition_checks(conditions)

    """
          # Rule: #{rule["name"] || rule_id}
          host =~ ~r/#{escape_regex(host_pattern)}/ #{condition_checks} ->
            %{
              rule_id: "#{rule_id}",
              rule_name: "#{rule["name"] || ""}",
              priority: #{rule["priority"] || 100},
              continue: #{continue},
              request_transformations: #{inspect(request_transformations)},
              response_transformations: #{inspect(response_transformations)},
              metadata: #{inspect(rule["metadata"] || %{})}
            }
    """
  end

  defp generate_condition_checks([]), do: ""

  defp generate_condition_checks(conditions) do
    checks =
      Enum.map(conditions, fn condition ->
        generate_single_condition_check(condition)
      end)

    " and " <> Enum.join(checks, " and ")
  end

  defp generate_single_condition_check(%{"type" => "method", "value" => method}) do
    "method == \"#{method}\""
  end

  defp generate_single_condition_check(%{
         "type" => "path",
         "operator" => "equals",
         "pattern" => pattern
       }) do
    "path == \"#{pattern}\""
  end

  defp generate_single_condition_check(%{
         "type" => "path",
         "operator" => "starts_with",
         "pattern" => pattern
       }) do
    "String.starts_with?(path, \"#{pattern}\")"
  end

  defp generate_single_condition_check(%{
         "type" => "path",
         "operator" => "ends_with",
         "pattern" => pattern
       }) do
    "String.ends_with?(path, \"#{pattern}\")"
  end

  defp generate_single_condition_check(%{
         "type" => "path",
         "operator" => "contains",
         "pattern" => pattern
       }) do
    "String.contains?(path, \"#{pattern}\")"
  end

  defp generate_single_condition_check(%{
         "type" => "path",
         "operator" => "matches",
         "pattern" => pattern
       }) do
    "path =~ ~r/#{escape_regex(pattern)}/"
  end

  defp generate_single_condition_check(%{"type" => "path_regex", "value" => pattern}) do
    "path =~ ~r/#{escape_regex(pattern)}/"
  end

  defp generate_single_condition_check(%{"type" => "header_exists", "value" => header_name}) do
    "header_exists?(headers, \"#{header_name}\")"
  end

  defp generate_single_condition_check(%{
         "type" => "header_equals",
         "name" => name,
         "value" => value
       }) do
    "get_header(headers, \"#{name}\") == \"#{value}\""
  end

  defp generate_single_condition_check(%{
         "type" => "header_contains",
         "name" => name,
         "value" => value
       }) do
    "header_contains?(headers, \"#{name}\", \"#{value}\")"
  end

  defp generate_single_condition_check(%{"type" => "query_param_exists", "value" => param_name}) do
    "query_param_exists?(path, \"#{param_name}\")"
  end

  defp generate_single_condition_check(%{
         "type" => "query_param_equals",
         "name" => name,
         "value" => value
       }) do
    "get_query_param(path, \"#{name}\") == \"#{value}\""
  end

  defp generate_single_condition_check(%{"type" => "protocol", "value" => protocol}) do
    "scheme == \"#{protocol}\""
  end

  defp generate_single_condition_check(condition) do
    Logger.warning("Unknown condition type in compiled rules: #{inspect(condition)}")
    "true"
  end

  defp generate_helper_functions do
    """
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
          %URI{query: nil} -> nil
          %URI{query: query} ->
            case URI.decode_query(query) do
              %{^param_name => value} -> value
              _ -> nil
            end
        end
      end
    """
  end

  defp escape_regex(pattern) do
    pattern
    |> String.replace("\\", "\\\\\\\\")
    |> String.replace("/", "\\/")
  end
end
