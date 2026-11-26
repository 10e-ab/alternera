defmodule AlterneraProxy.Resource.VerifiersTest do
  @moduledoc """
  One test per contract rule (data-model.md § Validation rules 1–8): a
  resource that breaks it fails to compile, naming the resource and the rule.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  @domain AlterneraProxy.Resource.Sample

  defp compile_error(name, body) do
    module = Module.concat(AlterneraProxy.Resource.Bad, name)

    source = """
    defmodule #{inspect(module)} do
    #{body}
    end
    """

    # Compiling at run time warns about consolidated protocols; the error is
    # what the test is about.
    {error, _warnings} =
      with_io(:stderr, fn ->
        assert_raise Spark.Error.DslError, fn -> Code.compile_string(source) end
      end)

    message = Exception.message(error)
    assert message =~ inspect(module), "the error does not name the resource: #{message}"
    message
  end

  # A resource that keeps every rule, with `extra` added to it.
  defp valid(id, extra \\ "", section \\ nil) do
    """
    use AlterneraProxy.Resource,
      domain: #{inspect(@domain)},
      id: "#{id}",
      table: "#{id}s",
      validate_domain_inclusion?: false

    #{section || ~s|alternera_resource do\n  label "Bad"\n  list_fields [:code]\nend|}

    attributes do
      uuid_primary_key :id
      attribute :code, :string, allow_nil?: false, public?: true
      attribute :secret, :string
    end

    identities do
      identity :code, [:code]
    end

    actions do
      defaults [:read, :destroy, create: :*, update: :*]
    end

    #{extra}
    """
  end

  test "the valid baseline compiles" do
    source = "defmodule AlterneraProxy.Resource.Bad.Fine do\n#{valid("fine")}\nend"
    {modules, _warnings} = with_io(:stderr, fn -> Code.compile_string(source) end)
    assert {AlterneraProxy.Resource.Bad.Fine, _} = List.keyfind(modules, AlterneraProxy.Resource.Bad.Fine, 0)
    assert AlterneraProxy.Resource.Verifiers.problems(AlterneraProxy.Resource.Bad.Fine) == []
  end

  test "rule 1: a resource without tenant scoping" do
    message =
      compile_error(NoTenant, """
      use Ash.Resource,
        domain: #{inspect(@domain)},
        validate_domain_inclusion?: false,
        extensions: [AlterneraProxy.Resource.Extension]

      alternera_resource do
        label "No tenant"
        list_fields [:code]
      end

      attributes do
        uuid_primary_key :id
        attribute :code, :string, public?: true
      end
      """)

    assert message =~ "rule 1 (tenant scoping)"
  end

  test "rule 1: a global multitenancy" do
    message = compile_error(Global, valid("global", "multitenancy do\n  global? true\nend"))
    assert message =~ "rule 1 (tenant scoping)"
  end

  test "rule 2: another schema" do
    message = compile_error(OtherSchema, valid("other_schema", ~s|postgres do\n  schema "public"\nend|))
    assert message =~ "rule 2 (data layer)"
  end

  test "rule 3: a resource without the policy prefix" do
    message =
      compile_error(NoPolicies, """
      use Ash.Resource,
        domain: #{inspect(@domain)},
        validate_domain_inclusion?: false,
        data_layer: AshPostgres.DataLayer,
        extensions: [AlterneraProxy.Resource.Extension]

      postgres do
        repo AlterneraProxy.Resource.Repo
        table "no_policies"
      end

      multitenancy do
        strategy :attribute
        attribute :tenant_id
      end

      alternera_resource do
        label "No policies"
        list_fields [:code]
      end

      attributes do
        uuid_primary_key :id
        attribute :tenant_id, :uuid, allow_nil?: false
        attribute :code, :string, public?: true
      end
      """)

    assert message =~ "rule 3 (policies)"
  end

  test "rule 4: a lookup key without an identity of its own" do
    section = ~s|alternera_resource do\n  label "Bad"\n  list_fields [:code]\n  lookup_key :secret\nend|
    message = compile_error(LookupKey, valid("lookup_key", "", section))
    assert message =~ "rule 4 (lookup key)"
  end

  test "rule 5: an exposed action that does not exist" do
    section =
      ~s|alternera_resource do\n  label "Bad"\n  list_fields [:code]\n  expose mcp: [:archive]\nend|

    message = compile_error(Expose, valid("expose", "", section))
    assert message =~ "rule 5 (exposure)"
    assert message =~ ":archive"
  end

  test "rule 5: an exposed or read-only name that is no generic action" do
    section =
      ~s|alternera_resource do\n  label "Bad"\n  list_fields [:code]\n  expose api: [:index, :read]\n  read_only_actions [:create]\nend|

    message = compile_error(ExposeGeneric, valid("expose_generic", "", section))
    assert message =~ "rule 5 (exposure)"
    assert message =~ "expose api: :read is not a generic action"
    assert message =~ "read_only_actions :create is not a generic action"
  end

  test "rule 6: a list field that is not public" do
    section = ~s|alternera_resource do\n  label "Bad"\n  list_fields [:code, :secret]\nend|
    message = compile_error(ListFields, valid("list_fields", "", section))
    assert message =~ "rule 6 (list fields)"
  end

  test "rule 8: a cache whose ttl_ms is not a positive integer" do
    for bad <- ["ttl_ms: 0", "ttl_ms: -5", "ttl: 10"] do
      section = ~s|alternera_resource do\n  label "Bad"\n  list_fields [:code]\n  cache #{bad}\nend|
      name = Module.concat(Cache, "C#{System.unique_integer([:positive])}")
      message = compile_error(name, valid("cache_#{System.unique_integer([:positive])}", "", section))
      assert message =~ "rule 8 (cache)"
    end
  end

  test "rule 7: a paper trail turned to another mode" do
    message =
      compile_error(History, valid("history", "paper_trail do\n  change_tracking_mode :changes_only\nend"))

    assert message =~ "rule 7 (history)"
  end
end
