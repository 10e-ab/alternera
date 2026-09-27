defmodule ReactiveProxy.ExportImport.Archive do
  @moduledoc """
  Creates and extracts ZIP archives for bulk export/import.
  """

  require Logger

  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.ExportImport.{Exporter, Format}
  alias ReactiveProxy.Testing.TestMasking

  @doc """
  Creates a ZIP archive containing all exported resources.

  `include_settings: false` leaves `settings.yaml` out — the tests-only and
  rules-only exports use it, so importing one of those archives cannot touch
  the destination's tenant settings. `meta.yaml`'s `resource_counts` say what
  the archive actually carries, `settings` included (1 or 0).

  `scope` (a `t:ReactiveProxy.DataMasker.scope/0`, default `:unmasked`) is for
  an actor who may not see this tenant's recorded data unmasked
  (`ReactiveProxy.MaskingAccess`): every test is exported through
  `ReactiveProxy.Testing.TestMasking.mask/2`, its file-stored bodies (and any
  binary/oversized body a `bodies/` sidecar file carries) through
  `Exporter.export_test/2`'s own `scope` handling, and `meta.yaml` is marked
  `"masked" => true` with the mask token in use. Routing rules and tenant
  settings hold no recorded values, so `scope` never changes them. Under
  `:unmasked` the archive is byte for byte what it was before `scope` existed.

  Returns `{:ok, zip_binary}` or `{:error, reason}`.
  """
  def create_archive(tests, rules, tenant, opts \\ []) do
    tenant_name = opts[:tenant_name] || tenant.name
    include_settings = Keyword.get(opts, :include_settings, true)
    scope = Keyword.get(opts, :scope, :unmasked)

    meta =
      %{
        "format_version" => Format.current_version(),
        "exported_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "source_tenant" => tenant_name,
        "resource_counts" => %{
          "tests" => length(tests),
          "rules" => length(rules),
          "settings" => if(include_settings, do: 1, else: 0)
        }
      }
      |> mark_masked(scope)

    files = [{"meta.yaml", Exporter.to_yaml(meta)}]

    # Settings
    files =
      if include_settings do
        settings_yaml = tenant |> Exporter.export_settings() |> Exporter.to_yaml()
        [{"settings.yaml", settings_yaml} | files]
      else
        files
      end

    # Entry names are derived from resource names, which are neither unique
    # nor distinct once sanitised; a second resource landing on a taken name
    # gets a numbered suffix instead of overwriting the first.
    used = MapSet.new(["meta.yaml", "settings.yaml"])

    # Rules
    {files, used} =
      Enum.reduce(rules, {files, used}, fn rule, {acc_files, used} ->
        rule_map = Exporter.export_rule(rule)
        filename = unique_filename("rules/#{sanitize_filename(rule.name)}.yaml", used)
        {[{filename, Exporter.to_yaml(rule_map)} | acc_files], MapSet.put(used, filename)}
      end)

    # Tests (organized by type)
    {files, bodies, _used} =
      Enum.reduce(tests, {files, %{}, used}, &add_test_entry(&1, &2, scope))

    # Add body files
    files =
      Enum.reduce(bodies, files, fn {hash, data}, acc ->
        [{"bodies/#{hash}.bin", data} | acc]
      end)

    # Create ZIP
    zip_entries = Enum.map(files, fn {name, content} -> {String.to_charlist(name), content} end)

    case :zip.create(~c"export.zip", zip_entries, [:memory]) do
      {:ok, {_filename, zip_binary}} ->
        {:ok, zip_binary}

      {:error, reason} ->
        Logger.error("Failed to create ZIP archive: #{inspect(reason)}")
        {:error, "Failed to create archive: #{inspect(reason)}"}
    end
  end

  @doc """
  Extracts a ZIP archive and returns parsed contents.

  Returns `{:ok, contents}` or `{:error, reason}` where contents is:
  ```
  %{
    meta: map,
    settings: map | nil,
    rules: [map],
    tests: [map],
    bodies: %{hash => binary}
  }
  ```
  """
  # Maximum total decompressed size: 100MB
  @max_extract_size 100 * 1024 * 1024
  # Maximum number of entries in a ZIP archive
  @max_entry_count 10_000

  def extract_archive(zip_binary) when is_binary(zip_binary) do
    case :zip.unzip(zip_binary, [:memory]) do
      {:ok, entries} ->
        entry_count = length(entries)

        total_size =
          Enum.reduce(entries, 0, fn {_name, content}, acc -> acc + byte_size(content) end)

        cond do
          entry_count > @max_entry_count ->
            Logger.error(
              "ZIP archive exceeds maximum entry count: #{entry_count} entries (max #{@max_entry_count})"
            )

            {:error, "Archive has too many entries: #{entry_count} (max #{@max_entry_count})"}

          total_size > @max_extract_size ->
            Logger.error(
              "ZIP archive exceeds maximum size: #{total_size} bytes (max #{@max_extract_size})"
            )

            {:error,
             "Archive too large: decompressed size exceeds #{div(@max_extract_size, 1024 * 1024)}MB limit"}

          true ->
            parse_entries(entries)
        end

      {:error, reason} ->
        Logger.error("Failed to extract ZIP archive: #{inspect(reason)}")
        {:error, "Failed to extract archive: #{inspect(reason)}"}
    end
  end

  defp parse_entries(entries) do
    result = %{meta: nil, settings: nil, rules: [], tests: [], bodies: %{}}

    result =
      Enum.reduce(entries, result, fn {filename_charlist, content}, acc ->
        classify_and_parse(to_string(filename_charlist), content, acc)
      end)

    {:ok, result}
  end

  defp classify_and_parse("meta.yaml", content, acc),
    do: parse_yaml_into(content, acc, :meta)

  defp classify_and_parse("settings.yaml", content, acc),
    do: parse_yaml_into(content, acc, :settings)

  defp classify_and_parse("bodies/" <> _ = filename, content, acc) do
    hash = filename |> Path.basename() |> Path.rootname()
    %{acc | bodies: Map.put(acc.bodies, hash, content)}
  end

  defp classify_and_parse(filename, content, acc) do
    cond do
      String.starts_with?(filename, "rules/") and String.ends_with?(filename, ".yaml") ->
        parse_yaml_into_list(content, acc, :rules)

      String.starts_with?(filename, "tests/") and String.ends_with?(filename, ".yaml") ->
        parse_yaml_into_list(content, acc, :tests)

      true ->
        acc
    end
  end

  defp parse_yaml_into(content, acc, key) do
    case YamlElixir.read_from_string(content) do
      {:ok, parsed} ->
        Map.put(acc, key, parsed)

      {:error, reason} ->
        Logger.warning("Failed to parse YAML for #{key}: #{inspect(reason)}")
        acc
    end
  end

  defp parse_yaml_into_list(content, acc, key) do
    case YamlElixir.read_from_string(content) do
      {:ok, parsed} ->
        Map.update!(acc, key, &[parsed | &1])

      {:error, reason} ->
        Logger.warning("Failed to parse YAML entry for #{key}: #{inspect(reason)}")
        acc
    end
  end

  defp add_test_entry(test, {acc_files, acc_bodies, used}, scope) do
    # Header/query/body-attribute/condition/assertion/snapshot masking
    # (TestMasking) is independent of body-file masking
    # (Exporter.export_test/2's own `scope`); both are needed under a masked
    # scope, neither under `:unmasked`.
    masked_test = if scope == :unmasked, do: test, else: TestMasking.mask(test, scope)

    # The archive carries a bodies/ sidecar, so large and binary bodies
    # travel as references rather than inline
    test_map = Exporter.export_test(masked_test, bodies: :ref, scope: scope)
    type_dir = to_string(test.type) <> "s"

    filename =
      unique_filename("tests/#{type_dir}/#{sanitize_filename(test.name || test.id)}.yaml", used)

    acc_bodies = Map.merge(acc_bodies, collect_bodies(test, scope))

    {[{filename, Exporter.to_yaml(test_map)} | acc_files], acc_bodies, MapSet.put(used, filename)}
  end

  # Collect referenced bodies for both sides (file-stored bodies are read back
  # from disk; binary bodies are always referenced, never inlined). A body
  # `Exporter.effective_body/3` could not mask is left out here: the test's
  # own map already carries a `body_ref` for it (computed from the same
  # content, so the hash matches), and no sidecar entry for that hash is
  # exactly how the importer is told to leave it out.
  defp collect_bodies(test, scope) do
    Enum.reduce([:response, :request], %{}, fn side, acc ->
      case Exporter.effective_body(test, side, scope) do
        nil ->
          acc

        {:unavailable, _raw} ->
          acc

        {kind, body} ->
          body |> Exporter.extract_body(kind) |> elem(1) |> then(&Map.merge(acc, &1))
      end
    end)
  end

  # Only stamped when the archive is actually masked: an unmasked archive
  # must stay byte for byte what it was before this field existed.
  defp mark_masked(meta, :unmasked), do: meta

  defp mark_masked(meta, _scope) do
    Map.merge(meta, %{"masked" => true, "mask_token" => DataMasker.mask_value()})
  end

  defp unique_filename(filename, used) do
    if MapSet.member?(used, filename) do
      base = Path.rootname(filename)
      ext = Path.extname(filename)

      Enum.find_value(2..(MapSet.size(used) + 2), fn n ->
        candidate = "#{base}-#{n}#{ext}"
        if MapSet.member?(used, candidate), do: nil, else: candidate
      end)
    else
      filename
    end
  end

  defp sanitize_filename(nil), do: "unnamed"

  defp sanitize_filename(name) do
    name
    |> String.replace(~r/[^\w\s\-.]/, "_")
    |> String.replace(~r/\s+/, "_")
    |> String.downcase()
    |> String.trim("_")
    |> case do
      "" -> "unnamed"
      name -> name
    end
  end
end
