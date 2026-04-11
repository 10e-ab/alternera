defmodule ReactiveProxy.ExportImport.Importer do
  @moduledoc """
  Validates and applies imports of Tests, Rules, and Tenant Settings from YAML/ZIP.
  """

  require Logger

  alias ReactiveProxy.ExportImport.{Archive, Format}
  alias ReactiveProxy.RoutingRules.RoutingRule
  alias ReactiveProxy.Testing.Test, as: TestResource

  @type import_mode :: :create_only | :update_existing | :overwrite_all

  @doc """
  Validates an import file (YAML string or ZIP binary) and returns a preview.

  Returns `{:ok, preview}` or `{:error, errors}` where preview contains:
  - `:format_version` - the format version of the import
  - `:valid` - boolean
  - `:errors` - list of validation errors
  - `:warnings` - list of warnings
  - `:summary` - counts of creates/updates/skips per resource type
  - `:changes` - list of change details with diffs for updates
  """
  def validate(data, tenant_id, opts \\ []) do
    with {:ok, parsed} <- parse_input(data),
         {:ok, _version} <- validate_format_version(parsed) do
      build_preview(parsed, tenant_id, opts)
    end
  end

  @doc """
  Applies an import with the specified mode.

  Returns `{:ok, results}` or `{:error, reason}`.
  """
  def apply_import(data, tenant_id, mode, opts \\ []) do
    actor = opts[:actor]

    with {:ok, parsed} <- parse_input(data),
         {:ok, _version} <- validate_format_version(parsed) do
      results = %{
        tests: %{created: 0, updated: 0, skipped: 0, failed: 0},
        rules: %{created: 0, updated: 0, skipped: 0, failed: 0},
        settings: %{updated: 0}
      }

      include_tests = Keyword.get(opts, :include_tests, true)
      include_rules = Keyword.get(opts, :include_rules, true)
      include_settings = Keyword.get(opts, :include_settings, true)

      results =
        if include_tests, do: import_tests(parsed, tenant_id, mode, actor, results), else: results

      results =
        if include_rules, do: import_rules(parsed, tenant_id, mode, actor, results), else: results

      results =
        if include_settings, do: import_settings(parsed, tenant_id, actor, results), else: results

      Logger.info("Import completed for tenant #{tenant_id}: #{inspect(results)}")

      {:ok, results}
    end
  end

  # Parsing

  defp parse_input(data) when is_binary(data) do
    # Try ZIP first, then YAML
    case Archive.extract_archive(data) do
      {:ok, contents} ->
        {:ok, normalize_archive(contents)}

      {:error, _} ->
        case YamlElixir.read_from_string(data) do
          {:ok, parsed} -> {:ok, normalize_single(parsed)}
          {:error, reason} -> {:error, ["Failed to parse input: #{inspect(reason)}"]}
        end
    end
  end

  defp parse_input(_), do: {:error, ["Invalid input: expected binary data"]}

  defp normalize_archive(%{meta: meta, settings: settings, rules: rules, tests: tests} = archive) do
    bodies = Map.get(archive, :bodies, %{})

    # Resolve body_ref references in tests using the bodies map from the archive
    resolved_tests =
      (tests || [])
      |> Enum.map(fn test -> resolve_body_refs(test, bodies) end)

    %{
      format_version: (meta && meta["format_version"]) || 1,
      settings: settings,
      rules: rules || [],
      tests: resolved_tests
    }
  end

  defp resolve_body_refs(test, bodies) when is_map(test) and map_size(bodies) > 0 do
    case test do
      %{"response_text_body" => %{"body_ref" => "sha256:" <> hash}} ->
        case Map.get(bodies, hash) do
          nil ->
            Logger.warning("Body reference sha256:#{hash} not found in archive for test")
            test

          body_data ->
            Map.put(test, "response_text_body", body_data)
        end

      _ ->
        test
    end
  end

  defp resolve_body_refs(test, _bodies), do: test

  defp normalize_single(%{"resource_type" => "test"} = data) do
    %{format_version: data["format_version"] || 1, settings: nil, rules: [], tests: [data]}
  end

  defp normalize_single(%{"resource_type" => "routing_rule"} = data) do
    %{format_version: data["format_version"] || 1, settings: nil, rules: [data], tests: []}
  end

  defp normalize_single(%{"resource_type" => "tenant_settings"} = data) do
    %{format_version: data["format_version"] || 1, settings: data, rules: [], tests: []}
  end

  defp normalize_single(data) when is_map(data) do
    %{format_version: data["format_version"] || 1, settings: nil, rules: [], tests: []}
  end

  defp normalize_single(_data) do
    %{format_version: 1, settings: nil, rules: [], tests: []}
  end

  # Validation

  defp validate_format_version(%{format_version: version}) do
    case Format.validate_version(%{"format_version" => version}) do
      {:ok, v} -> {:ok, v}
      {:error, msg} -> {:error, [msg]}
    end
  end

  defp build_preview(parsed, tenant_id, _opts) do
    errors = []
    warnings = []

    # Check tests
    {test_summary, test_changes, test_errors} = preview_tests(parsed.tests, tenant_id)
    {rule_summary, rule_changes, rule_errors} = preview_rules(parsed.rules, tenant_id)

    settings_summary =
      if parsed.settings, do: %{update: 1}, else: %{update: 0}

    errors = errors ++ test_errors ++ rule_errors
    changes = test_changes ++ rule_changes

    preview = %{
      format_version: parsed.format_version,
      valid: errors == [],
      errors: errors,
      warnings: warnings,
      summary: %{
        tests: test_summary,
        rules: rule_summary,
        settings: settings_summary
      },
      changes: changes
    }

    {:ok, preview}
  end

  defp preview_tests(tests, tenant_id) do
    require Ash.Query

    summary = %{create: 0, update: 0, skip: 0}
    changes = []
    errors = []

    existing_tests =
      case Ash.read(TestResource, authorize?: false, tenant: tenant_id) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Failed to read existing tests for preview: #{inspect(error)}")
          []
      end

    existing_by_name =
      Map.new(existing_tests, fn t -> {t.name, t} end)

    {summary, changes, errors} =
      Enum.reduce(tests, {summary, changes, errors}, fn test_data, {sum, ch, errs} ->
        name = test_data["name"]

        cond do
          name == nil ->
            {sum, ch, ["Test missing required field: name" | errs]}

          Map.has_key?(existing_by_name, name) ->
            existing = existing_by_name[name]
            diff = compute_test_diff(test_data, existing)

            if map_size(diff) == 0 do
              # No actual changes — skip
              {%{sum | skip: sum.skip + 1}, ch, errs}
            else
              change = %{
                resource_type: "test",
                name: name,
                action: :update,
                diff: diff
              }

              {%{sum | update: sum.update + 1}, [change | ch], errs}
            end

          true ->
            change = %{resource_type: "test", name: name, action: :create, diff: %{}}
            {%{sum | create: sum.create + 1}, [change | ch], errs}
        end
      end)

    {summary, Enum.reverse(changes), Enum.reverse(errors)}
  end

  defp preview_rules(rules, tenant_id) do
    require Ash.Query

    summary = %{create: 0, update: 0, skip: 0}
    changes = []
    errors = []

    existing_rules =
      case Ash.read(RoutingRule, authorize?: false, tenant: tenant_id) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Failed to read existing rules for preview: #{inspect(error)}")
          []
      end

    existing_by_name =
      Map.new(existing_rules, fn r -> {r.name, r} end)

    {summary, changes, errors} =
      Enum.reduce(rules, {summary, changes, errors}, fn rule_data, {sum, ch, errs} ->
        name = rule_data["name"]

        cond do
          name == nil ->
            {sum, ch, ["Rule missing required field: name" | errs]}

          Map.has_key?(existing_by_name, name) ->
            existing = existing_by_name[name]
            diff = compute_rule_diff(rule_data, existing)

            if map_size(diff) == 0 do
              {%{sum | skip: sum.skip + 1}, ch, errs}
            else
              change = %{resource_type: "routing_rule", name: name, action: :update, diff: diff}
              {%{sum | update: sum.update + 1}, [change | ch], errs}
            end

          true ->
            change = %{resource_type: "routing_rule", name: name, action: :create, diff: %{}}
            {%{sum | create: sum.create + 1}, [change | ch], errs}
        end
      end)

    {summary, Enum.reverse(changes), Enum.reverse(errors)}
  end

  defp compute_test_diff(imported_data, existing) do
    field_mappings = [
      {"priority", :priority},
      {"enabled", :enabled},
      {"description", :description},
      {"conditions", :conditions},
      {"assertions", :assertions},
      {"labels", :labels}
    ]

    response_mappings = [
      {["response", "status_code"], :status_code},
      {["response", "delay_ms"], :response_delay_ms},
      {["response", "body"], :response_text_body},
      {["response", "content_type"], :response_content_type},
      {["response", "headers"], :response_headers}
    ]

    diff =
      Enum.reduce(field_mappings, %{}, fn {import_key, existing_key}, acc ->
        compare_field(acc, import_key, imported_data[import_key], Map.get(existing, existing_key))
      end)

    Enum.reduce(response_mappings, diff, fn {import_path, existing_key}, acc ->
      imported_val = get_in(imported_data, import_path)
      compare_field(acc, List.last(import_path), imported_val, Map.get(existing, existing_key))
    end)
  end

  defp compute_rule_diff(imported_data, existing) do
    field_mappings = [
      {"host_pattern", :host_pattern},
      {"priority", :priority},
      {"enabled", :enabled},
      {"continue", :continue},
      {"description", :description},
      {"conditions", :conditions},
      {"request_transformations", :request_transformations},
      {"response_transformations", :response_transformations},
      {"metadata", :metadata}
    ]

    Enum.reduce(field_mappings, %{}, fn {import_key, existing_key}, acc ->
      compare_field(acc, import_key, imported_data[import_key], Map.get(existing, existing_key))
    end)
  end

  defp compare_field(acc, _key, nil, _existing), do: acc

  defp compare_field(acc, key, imported, existing) do
    if normalize_value(imported) == normalize_value(existing) do
      acc
    else
      Map.put(acc, key, %{from: existing, to: imported})
    end
  end

  defp normalize_value(val) when is_atom(val), do: to_string(val)
  defp normalize_value(val), do: val

  # Import execution

  defp import_tests(%{tests: tests}, tenant_id, mode, actor, results) do
    require Ash.Query

    existing_tests =
      case Ash.read(TestResource, authorize?: false, tenant: tenant_id) do
        {:ok, tests} ->
          tests

        {:error, error} ->
          Logger.error("Failed to read existing tests for import: #{inspect(error)}")
          []
      end

    existing_by_name = Map.new(existing_tests, fn t -> {t.name, t} end)

    Enum.reduce(tests, results, fn test_data, acc ->
      name = test_data["name"]
      existing = Map.get(existing_by_name, name)

      case {existing, mode} do
        {nil, _} ->
          case create_test_from_import(test_data, tenant_id, actor) do
            {:ok, _} ->
              update_in(acc, [:tests, :created], &(&1 + 1))

            {:error, error} ->
              Logger.error("Failed to import test '#{name}': #{inspect(error)}")
              update_in(acc, [:tests, :failed], &(&1 + 1))
          end

        {_existing, :create_only} ->
          update_in(acc, [:tests, :skipped], &(&1 + 1))

        {existing, mode} when mode in [:update_existing, :overwrite_all] ->
          case update_test_from_import(existing, test_data, tenant_id, actor) do
            {:ok, _} ->
              update_in(acc, [:tests, :updated], &(&1 + 1))

            {:error, error} ->
              Logger.error("Failed to update test '#{name}': #{inspect(error)}")
              update_in(acc, [:tests, :failed], &(&1 + 1))
          end
      end
    end)
  end

  defp import_rules(%{rules: rules}, tenant_id, mode, actor, results) do
    require Ash.Query

    existing_rules =
      case Ash.read(RoutingRule, authorize?: false, tenant: tenant_id) do
        {:ok, rules} ->
          rules

        {:error, error} ->
          Logger.error("Failed to read existing rules for import: #{inspect(error)}")
          []
      end

    existing_by_name = Map.new(existing_rules, fn r -> {r.name, r} end)

    Enum.reduce(rules, results, fn rule_data, acc ->
      name = rule_data["name"]
      existing = Map.get(existing_by_name, name)

      case {existing, mode} do
        {nil, _} ->
          case create_rule_from_import(rule_data, tenant_id, actor) do
            {:ok, _} ->
              update_in(acc, [:rules, :created], &(&1 + 1))

            {:error, error} ->
              Logger.error("Failed to import rule '#{name}': #{inspect(error)}")
              update_in(acc, [:rules, :failed], &(&1 + 1))
          end

        {_existing, :create_only} ->
          update_in(acc, [:rules, :skipped], &(&1 + 1))

        {existing, mode} when mode in [:update_existing, :overwrite_all] ->
          case update_rule_from_import(existing, rule_data, tenant_id, actor) do
            {:ok, _} ->
              update_in(acc, [:rules, :updated], &(&1 + 1))

            {:error, error} ->
              Logger.error("Failed to update rule '#{name}': #{inspect(error)}")
              update_in(acc, [:rules, :failed], &(&1 + 1))
          end
      end
    end)
  end

  defp import_settings(%{settings: nil}, _tenant_id, _actor, results), do: results

  defp import_settings(%{settings: settings}, tenant_id, actor, results) do
    case Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        do_import_settings(settings, tenant, actor, results)

      {:error, error} ->
        Logger.error("Failed to load tenant #{tenant_id} for settings import: #{inspect(error)}")
        results
    end
  end

  defp do_import_settings(settings, tenant, actor, results) do
    # Apply recording settings
    recording = settings["recording"] || %{}

    case apply_settings_update(tenant, :update_recording, recording, actor) do
      {:ok, tenant} ->
        # Apply more settings categories
        tenant = try_update_settings(tenant, :update_protocol, settings["protocol"], actor)
        tenant = try_update_settings(tenant, :update_rate_limits, settings["rate_limits"], actor)
        tenant = try_update_settings(tenant, :update_pool_settings, settings["pool"], actor)
        tenant = try_update_settings(tenant, :update_masking, settings["masking"], actor)
        tenant = try_update_settings(tenant, :update_retention, settings["retention"], actor)

        tenant =
          try_update_settings(tenant, :update_storage_settings, settings["storage"], actor)

        _tenant =
          try_update_settings(
            tenant,
            :update_connection_quota,
            settings["connection_quota"],
            actor
          )

        update_in(results, [:settings, :updated], &(&1 + 1))

      {:error, error} ->
        Logger.error("Failed to import settings: #{inspect(error)}")
        results
    end
  end

  defp apply_settings_update(tenant, action, params, actor) when is_map(params) do
    # Convert string keys to atoms for Ash, skipping unknown keys
    atom_params =
      Enum.reduce(params, %{}, fn {k, v}, acc ->
        try do
          Map.put(acc, String.to_existing_atom(k), v)
        rescue
          ArgumentError ->
            Logger.warning("Skipping unknown settings key #{inspect(k)} for #{action}")
            acc
        end
      end)

    opts = if actor, do: [actor: actor], else: [authorize?: false]

    tenant
    |> Ash.Changeset.for_update(action, atom_params, opts)
    |> Ash.update()
  end

  defp apply_settings_update(tenant, _action, _params, _actor), do: {:ok, tenant}

  defp try_update_settings(tenant, action, params, actor) when is_map(params) do
    case apply_settings_update(tenant, action, params, actor) do
      {:ok, updated} ->
        updated

      {:error, error} ->
        Logger.error("Failed to apply #{action} settings: #{inspect(error)}")
        tenant
    end
  end

  defp try_update_settings(tenant, _action, _params, _actor), do: tenant

  # Resource creation from import data

  defp create_test_from_import(data, tenant_id, actor) do
    params =
      build_test_base_params(data)
      |> Map.put(:tenant_id, tenant_id)
      |> Map.merge(build_test_response_params(data))
      |> Map.merge(build_test_request_params(data))

    opts = build_ash_opts(tenant_id, actor)

    TestResource
    |> Ash.Changeset.for_create(:create, params, opts)
    |> Ash.create(Keyword.take(opts, [:tenant]))
  end

  defp update_test_from_import(existing, data, tenant_id, actor) do
    params =
      build_test_base_params(data)
      |> Map.merge(build_test_response_params(data))
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    opts = build_ash_opts(tenant_id, actor)

    existing
    |> Ash.Changeset.for_update(:update, params, opts)
    |> Ash.update(Keyword.take(opts, [:tenant]))
  end

  defp create_rule_from_import(data, tenant_id, actor) do
    params =
      build_rule_params(data)
      |> Map.put(:tenant_id, tenant_id)

    opts = build_ash_opts(tenant_id, actor)

    RoutingRule
    |> Ash.Changeset.for_create(:create, params, opts)
    |> Ash.create(Keyword.take(opts, [:tenant]))
  end

  defp update_rule_from_import(existing, data, tenant_id, actor) do
    params =
      build_rule_params(data)
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    opts = build_ash_opts(tenant_id, actor)

    existing
    |> Ash.Changeset.for_update(:update, params, opts)
    |> Ash.update(Keyword.take(opts, [:tenant]))
  end

  # Param builders

  defp build_test_base_params(data) do
    %{
      name: data["name"],
      type: safe_to_existing_atom(data["type"], :mock),
      description: data["description"],
      priority: data["priority"] || 100,
      enabled: data["enabled"] != false,
      conditions: data["conditions"] || %{},
      assertions: data["assertions"] || %{},
      labels: data["labels"] || %{}
    }
  end

  # TODO: When the response body is a map like %{"body_ref" => "sha256:abc..."},
  # resolve it against the archive's `bodies` map. Requires threading bodies through the import pipeline.
  defp build_test_response_params(data) do
    %{
      status_code: get_in(data, ["response", "status_code"]) || 200,
      response_delay_ms: get_in(data, ["response", "delay_ms"]) || 0,
      response_text_body: get_in(data, ["response", "body"]),
      response_content_type: get_in(data, ["response", "content_type"]),
      response_headers: get_in(data, ["response", "headers"]) || %{}
    }
  end

  defp build_test_request_params(data) do
    %{
      request_text_body: get_in(data, ["request", "body"]),
      request_content_type: get_in(data, ["request", "content_type"]),
      request_headers: get_in(data, ["request", "headers"]) || %{},
      query_params: get_in(data, ["request", "query_params"]) || %{}
    }
  end

  defp build_rule_params(data) do
    %{
      name: data["name"],
      description: data["description"],
      host_pattern: data["host_pattern"] || ".*",
      priority: data["priority"] || 100,
      enabled: data["enabled"] != false,
      continue: data["continue"] || false,
      conditions: data["conditions"] || [],
      request_transformations: data["request_transformations"] || [],
      response_transformations: data["response_transformations"] || [],
      metadata: data["metadata"] || %{}
    }
  end

  defp build_ash_opts(tenant_id, actor) do
    if actor,
      do: [tenant: tenant_id, actor: actor],
      else: [tenant: tenant_id, authorize?: false]
  end

  defp safe_to_existing_atom(nil, fallback), do: fallback

  defp safe_to_existing_atom(value, fallback) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError ->
      Logger.warning("Unknown type #{inspect(value)}, falling back to #{inspect(fallback)}")
      fallback
  end
end
