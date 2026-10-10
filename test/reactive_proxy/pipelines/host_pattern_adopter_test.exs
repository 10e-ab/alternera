defmodule ReactiveProxy.Pipelines.HostPatternAdopterTest do
  @moduledoc """
  Pipelines read host patterns with `ReactiveProxy.HostPattern`: the
  matcher, the per-host fast path in `Pipelines.Evaluator` and the
  compiled module's `has_pipelines_for_host?/1`, and the write-time
  validation of `Pipeline.host_pattern`.

  `async: false`: the fast path's entries live in the process-wide
  `:pipelines_cache` table.
  """
  use ExUnit.Case, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.HostPatternCases
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.Matcher
  alias ReactiveProxy.Pipelines.Pipeline

  @table :pipelines_cache

  # The pipelines adopter: (pattern, host, port) -> boolean, every tier.
  defp pipeline_match?(pattern, host, port),
    do: Matcher.host_matches?(%{host_pattern: pattern}, %{host: host, port: port})

  describe "Matcher.host_matches?/2 on the conformance rows" do
    for %{row: row, pattern: pattern, host: host, port: port, expected: expected} <-
          HostPatternCases.match_rows() do
      @tag row: row
      test "row #{row}: #{inspect(pattern)} vs #{inspect(host)} port #{inspect(port)}" do
        assert pipeline_match?(unquote(pattern), unquote(host), unquote(port)) ==
                 unquote(expected)
      end
    end
  end

  # What every pattern shape matched before `HostPattern` (a glob compiled
  # to an anchored case-insensitive regex, `:port` split off), and still
  # matches.
  describe "pattern meanings kept from the glob matcher" do
    test "a bare host is exact, case-insensitive" do
      assert pipeline_match?("api.example.com", "API.example.com", 443)
      refute pipeline_match?("api.example.com", "www.api.example.com", 443)
      refute pipeline_match?("example.com", "www.example.com", 443)
    end

    test "*.x matches any depth below x and never x" do
      assert pipeline_match?("*.example.com", "a.example.com", 443)
      assert pipeline_match?("*.example.com", "a.b.example.com", 443)
      refute pipeline_match?("*.example.com", "example.com", 443)
      refute pipeline_match?("*.example.com", "badexample.com", 443)
    end

    test "globs keep their regex" do
      assert pipeline_match?("api-*", "api-v1", 80)
      refute pipeline_match?("api-*", "web-api", 80)
      assert pipeline_match?("*.*.internal", "a.b.internal", 80)
      refute pipeline_match?("*.*.internal", "a.internal", 80)
      assert pipeline_match?("localhost*", "localhost2", 80)
      assert pipeline_match?("*example.com", "myexample.com", 80)
      assert pipeline_match?("*example.com", "example.com", 80)
      assert pipeline_match?("api.*.com", "api.x.com", 80)
    end

    test "a pattern with a port matches that port only" do
      assert pipeline_match?("*.local:443", "erp.local", 443)
      refute pipeline_match?("*.local:443", "erp.local", 80)
      assert pipeline_match?("^api\\..*:8443", "api.x", 8443)
      refute pipeline_match?("^api\\..*:8443", "api.x", 443)
    end

    test "the catch-alls match every host" do
      for pattern <- ["*", ".*", "^.*$"] do
        assert pipeline_match?(pattern, "anything.example", 443), pattern
      end
    end

    test "a pattern that does not parse matches nothing" do
      refute pipeline_match?("example\\.com", "example.com", 443)
      refute pipeline_match?("**.example.com", "a.example.com", 443)
    end
  end

  test "host_pattern_matches?/2 ignores the pattern's port" do
    assert Matcher.host_pattern_matches?("*.local:443", "erp.local")
    assert Matcher.host_pattern_matches?("API.example.com", "api.example.com.")
    refute Matcher.host_pattern_matches?("*.local", "local")
  end

  describe "Evaluator.has_pipelines_for_host?/2" do
    setup do
      checkout_proxy_repos!()
      tenant = create_tenant()
      on_exit(fn -> Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id) end)
      {:ok, tenant: tenant}
    end

    defp create_pipeline!(tenant, host_pattern) do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "host #{System.unique_integer([:positive])}",
          host_pattern: host_pattern,
          priority: 100,
          enabled: true
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)
    end

    defp host_entries(tenant_id) do
      for {{^tenant_id, :host_has_pipelines, host}, verdict} <- :ets.tab2list(@table),
          is_binary(host),
          do: {host, verdict}
    end

    test "exact and suffix patterns answer from the index and cache no per-host entry",
         %{tenant: tenant} do
      create_pipeline!(tenant, "api.example.com")
      create_pipeline!(tenant, "*.svc.example.com")
      Pipelines.clear_cache(tenant.id)

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "API.example.com.") ==
               :has_pipelines

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "a.b.svc.example.com") ==
               :has_pipelines

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "svc.example.com") ==
               :no_pipelines

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "other.org") ==
               :no_pipelines

      assert host_entries(tenant.id) == []
    end

    test "a pattern-tier pipeline caches the per-host answer, host normalised",
         %{tenant: tenant} do
      create_pipeline!(tenant, "api-*.example.com")
      Pipelines.clear_cache(tenant.id)

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "API-1.example.com") ==
               :has_pipelines

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "other.org") ==
               :no_pipelines

      assert Enum.sort(host_entries(tenant.id)) ==
               [{"api-1.example.com", true}, {"other.org", false}]
    end

    test "an any-host pipeline answers yes without a per-host entry", %{tenant: tenant} do
      create_pipeline!(tenant, "*")
      Pipelines.clear_cache(tenant.id)

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "anything.example") ==
               :has_pipelines

      assert host_entries(tenant.id) == []
    end

    test "a pipeline change drops the index", %{tenant: tenant} do
      create_pipeline!(tenant, "api.example.com")
      Pipelines.clear_cache(tenant.id)

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "new.example.com") ==
               :no_pipelines

      create_pipeline!(tenant, "new.example.com")
      Pipelines.clear_cache(tenant.id)

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "new.example.com") ==
               :has_pipelines
    end
  end

  describe "Pipeline host_pattern validation" do
    setup do
      checkout_proxy_repos!()
      {:ok, tenant: create_tenant()}
    end

    defp create(tenant, host_pattern) do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "v #{System.unique_integer([:positive])}",
          host_pattern: host_pattern,
          priority: 100
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create(tenant: tenant.id)
    end

    test "every tier is accepted", %{tenant: tenant} do
      for pattern <-
            ~w(api.example.com *.example.com api-*.example.com ^api\\d+\\.example\\.com$ * erp.local:443 [::1]:8443) do
        assert {:ok, _} = create(tenant, pattern), pattern
      end
    end

    test "a malformed pattern is refused with the field named", %{tenant: tenant} do
      for pattern <- [
            "example\\.com",
            "**.example.com",
            "ms..com",
            "localhost:808*",
            "^(unclosed"
          ] do
        assert {:error, %Ash.Error.Invalid{errors: errors}} = create(tenant, pattern)
        assert Enum.any?(errors, &(&1.field == :host_pattern)), pattern

        assert Enum.any?(errors, &(Exception.message(&1) =~ "is not a host pattern")),
               pattern
      end
    end

    test "a stored pattern is not re-checked when another field changes", %{tenant: tenant} do
      {:ok, pipeline} = create(tenant, "api.example.com")

      {1, _} =
        ReactiveProxy.Repo.query!(
          "UPDATE pipelines SET host_pattern = $1 WHERE id = $2",
          ["example\\.com", Ecto.UUID.dump!(pipeline.id)]
        )
        |> then(&{&1.num_rows, &1})

      stored = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

      assert {:ok, _} =
               stored
               |> Ash.Changeset.for_update(:update, %{enabled: false},
                 authorize?: false,
                 tenant: tenant.id
               )
               |> Ash.update(tenant: tenant.id)
    end
  end
end
