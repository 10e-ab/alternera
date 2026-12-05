defmodule Alternera.Pipelines.Hooks do
  @moduledoc """
  What `Pipelines` asks of `Testing`, `ExportImport` and `Assistant`, which sit
  above it: the contract, and the calls that go to it.

  Tenant variables are `Testing` resources, and pipeline steps resolve them
  from `Testing.VariableSubstitutor`'s per-node cache. `Testing` depends on
  `Pipelines`, so this module does not reference it. Each call goes to the
  implementation `config/config.exs` names under `:pipelines_hooks`
  (`Alternera.Application.PipelinesHooks`), looked up when the hook runs.

  What a hook raises reaches its caller.
  """

  @doc "`Testing.VariableSubstitutor.load_variables_with_secrets/2`."
  @callback load_variables_with_secrets(
              tenant_id :: String.t() | nil,
              environment_id :: String.t() | nil
            ) :: {map(), [String.t()]}

  @doc "`Testing.VariableSubstitutor.fetch_variables_with_secrets/2`: `:error` when the read failed."
  @callback fetch_variables_with_secrets(
              tenant_id :: String.t(),
              environment_id :: String.t() | nil
            ) :: {:ok, {map(), [String.t()]}} | :error

  @doc "See `c:fetch_variables_with_secrets/2`."
  def fetch_variables_with_secrets(tenant_id, environment_id),
    do: impl().fetch_variables_with_secrets(tenant_id, environment_id)

  @doc "`Testing.VariableSubstitutor.variable_names/2`: names only, no value read."
  @callback variable_names(tenant_id :: String.t() | nil, environment_id :: String.t() | nil) ::
              %{plain: [String.t()], secret: [String.t()]}

  @doc "See `c:variable_names/2`."
  def variable_names(tenant_id, environment_id),
    do: impl().variable_names(tenant_id, environment_id)

  @doc "`Testing.VariableSubstitutor.variable_names_everywhere/1`: names only, no value read."
  @callback variable_names_everywhere(tenant_id :: String.t() | nil) ::
              [%{environment: String.t() | nil, plain: [String.t()], secret: [String.t()]}]

  @doc "See `c:variable_names_everywhere/1`."
  def variable_names_everywhere(tenant_id), do: impl().variable_names_everywhere(tenant_id)

  @doc "`Testing.VariableSubstitutor.invalidate_cache/1`."
  @callback invalidate_variable_cache(tenant_id :: String.t() | nil) :: term()

  @doc "See `c:load_variables_with_secrets/2`."
  def load_variables_with_secrets(tenant_id, environment_id),
    do: impl().load_variables_with_secrets(tenant_id, environment_id)

  @doc "`Testing.PipelineTests.freeze/2`: the tests a release keeps of its pipelines."
  @callback freeze_pipeline_tests(pipeline_ids :: [String.t()], tenant_id :: String.t()) ::
              {:ok, %{String.t() => [map()]}} | {:error, term()}

  @doc """
  `ExportImport.Exporter.export_release/2` as YAML: a release's file.
  With `include_files?` false the uploaded files its steps pin are left
  out of it and named by digest in `files_left_out`.
  """
  @callback export_release_yaml(release :: map(), scope :: term(), include_files? :: boolean()) ::
              {:ok, %{yaml: String.t(), files_left_out: [String.t()]}} | {:error, term()}

  @doc """
  The release's file as a directory (`ExportImport.ReleaseDirectory`):
  each path with its bytes, sorted by path. `include_files?` as
  `c:export_release_yaml/3`.
  """
  @callback export_release_files(release :: map(), scope :: term(), include_files? :: boolean()) ::
              {:ok, %{files: [{String.t(), binary()}], files_left_out: [String.t()]}}
              | {:error, term()}

  @doc """
  The release as the directory written to git
  (`Pipelines.EnvironmentGit`): `source` adds `"environment"` and
  `"promoted_by"` to its `source` (`ReleaseDirectory.files/2`), and
  `frozen_tests` `:left_out` drops every pipeline's frozen tests. The step
  files it pins are carried.
  """
  @callback git_release_files(
              release :: map(),
              scope :: term(),
              source :: map(),
              frozen_tests :: :masked | :left_out
            ) :: {:ok, [{String.t(), binary()}]} | {:error, term()}

  @doc """
  A release directory read from git (`Pipelines.EnvironmentGitPoll`)
  imported into tenant `tenant_id` as `actor`, as a ZIP of it is
  (`ExportImport.Importer.apply_import/4`): its pipelines saved as they
  stand in it, then one ready release, which keeps `git` (the branch and
  commit read) in `imported_from["git"]`. `{:ok, release_number}`, or
  `{:error, message}` saying why no release was made.
  """
  @callback import_release_files(
              files :: [{String.t(), binary()}],
              tenant_id :: String.t(),
              actor :: term(),
              git :: %{branch: String.t(), commit: String.t()}
            ) :: {:ok, pos_integer()} | {:error, String.t()}

  @doc """
  The `release.yaml` header of a release directory read from git
  (`ExportImport.ReleaseDirectory.read/1`): `{:ok, map}`, or `{:error,
  messages}` (logged) when it is not a release directory.
  """
  @callback release_header(files :: [{String.t(), binary()}]) ::
              {:ok, map()} | {:error, [String.t()]}

  @doc "See `c:release_header/1`."
  def release_header(files), do: impl().release_header(files)

  @doc "See `c:import_release_files/4`."
  def import_release_files(files, tenant_id, actor, git),
    do: impl().import_release_files(files, tenant_id, actor, git)

  @doc "See `c:git_release_files/4`."
  def git_release_files(release, scope, source, frozen_tests),
    do: impl().git_release_files(release, scope, source, frozen_tests)

  @doc "See `c:invalidate_variable_cache/1`."
  def invalidate_variable_cache(tenant_id), do: impl().invalidate_variable_cache(tenant_id)

  @doc "See `c:freeze_pipeline_tests/2`."
  def freeze_pipeline_tests(pipeline_ids, tenant_id),
    do: impl().freeze_pipeline_tests(pipeline_ids, tenant_id)

  @doc "See `c:export_release_yaml/3`."
  def export_release_yaml(release, scope, include_files?),
    do: impl().export_release_yaml(release, scope, include_files?)

  @doc "See `c:export_release_files/3`."
  def export_release_files(release, scope, include_files?),
    do: impl().export_release_files(release, scope, include_files?)

  @doc """
  `Testing.AssertionSchemas.test_uses/1`: `{name, use}` for each registry
  schema a test's assertions or a pipeline test's expectations name
  (`SchemaRegistry.UsedBy`).
  """
  @callback schema_test_uses(tenant_id :: String.t()) ::
              {:ok, [{String.t(), map()}]} | {:error, term()}

  @doc "See `c:schema_test_uses/1`."
  def schema_test_uses(tenant_id), do: impl().schema_test_uses(tenant_id)

  @doc """
  `Assistant.ContextOverrides.disabled_names/2` for recipes: the slugs of the
  recipes a tenant turned off, which `Pipelines.RecipeIndex` serves no more.
  """
  @callback disabled_recipes(tenant_id :: String.t()) :: MapSet.t(String.t())

  @doc "See `c:disabled_recipes/1`."
  def disabled_recipes(tenant_id), do: impl().disabled_recipes(tenant_id)

  defp impl, do: Application.fetch_env!(:alternera, :pipelines_hooks)
end
