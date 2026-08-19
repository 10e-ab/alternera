defmodule ReactiveProxy.Testing.BodyPathsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.BodyPaths

  describe "extract_paths/1" do
    test "extracts nested object key-paths in ignore-rule syntax" do
      paths = BodyPaths.extract_paths(%{"a" => %{"b" => 1}, "c" => true})

      assert MapSet.member?(paths, "$.a")
      assert MapSet.member?(paths, "$.a.b")
      assert MapSet.member?(paths, "$.c")
    end

    test "collapses array indexes to []" do
      paths =
        BodyPaths.extract_paths(%{
          "items" => [%{"sku" => "a"}, %{"sku" => "b", "extra" => 1}]
        })

      assert MapSet.member?(paths, "$.items")
      assert MapSet.member?(paths, "$.items[].sku")
      assert MapSet.member?(paths, "$.items[].extra")
      refute Enum.any?(paths, &String.contains?(&1, "[0]"))
    end

    test "handles nested arrays of objects" do
      paths =
        BodyPaths.extract_paths(%{
          "data" => %{"rows" => [%{"cells" => [%{"v" => 1}]}]}
        })

      assert MapSet.member?(paths, "$.data.rows[].cells[].v")
    end

    test "an array of scalars contributes only the array's own path" do
      paths = BodyPaths.extract_paths(%{"tags" => ["a", "b"]})
      assert MapSet.member?(paths, "$.tags")
      refute Enum.any?(paths, &String.starts_with?(&1, "$.tags[]"))
    end

    test "a scalar root yields no paths" do
      assert BodyPaths.extract_paths(42) == MapSet.new()
    end
  end

  describe "merge_samples/1" do
    test "counts path presence per sample" do
      samples = [
        %{"a" => 1, "b" => 2},
        %{"a" => 1},
        %{"a" => 1, "b" => 5}
      ]

      freq = BodyPaths.merge_samples(samples)

      assert freq["$.a"] == 3
      assert freq["$.b"] == 2
    end

    test "a path appearing several times inside one sample counts once" do
      samples = [%{"items" => [%{"sku" => 1}, %{"sku" => 2}]}]

      freq = BodyPaths.merge_samples(samples)
      assert freq["$.items[].sku"] == 1
    end

    test "empty sample list merges to an empty map" do
      assert BodyPaths.merge_samples([]) == %{}
    end
  end

  describe "drifted_paths/2 — added rule (>= 3 samples AND >= 20%)" do
    test "a path present in 3 of 10 samples is added" do
      mock = %{"name" => "x"}

      samples =
        Enum.map(1..10, fn i ->
          if i <= 3, do: %{"name" => "x", "vat_id" => "v"}, else: %{"name" => "x"}
        end)

      %{added: added} = BodyPaths.drifted_paths(mock, samples)
      assert added["$.vat_id"] == 3
    end

    test "a path present in only 2 samples is not added regardless of share" do
      mock = %{"name" => "x"}

      samples = [
        %{"name" => "x", "vat_id" => "v"},
        %{"name" => "x", "vat_id" => "v"}
      ]

      %{added: added} = BodyPaths.drifted_paths(mock, samples)
      refute Map.has_key?(added, "$.vat_id")
    end

    test "a path in 3 of 20 samples (15%) is not added" do
      mock = %{"name" => "x"}

      samples =
        Enum.map(1..20, fn i ->
          if i <= 3, do: %{"name" => "x", "vat_id" => "v"}, else: %{"name" => "x"}
        end)

      %{added: added} = BodyPaths.drifted_paths(mock, samples)
      refute Map.has_key?(added, "$.vat_id")
    end

    test "paths already present in the mock are never added" do
      mock = %{"name" => "x"}
      samples = Enum.map(1..5, fn _ -> %{"name" => "y"} end)

      %{added: added} = BodyPaths.drifted_paths(mock, samples)
      assert added == %{}
    end
  end

  describe "drifted_paths/2 — removed rule (absent from ALL, >= 5 samples)" do
    test "a mock path absent from all 5 samples is removed with count = sampled" do
      mock = %{"name" => "x", "legacy_ref" => "L"}
      samples = Enum.map(1..5, fn _ -> %{"name" => "x"} end)

      %{removed: removed} = BodyPaths.drifted_paths(mock, samples)
      assert removed["$.legacy_ref"] == 5
    end

    test "a path absent from some but present in one sample is optionality, not removal" do
      mock = %{"name" => "x", "legacy_ref" => "L"}

      samples = [
        %{"name" => "x", "legacy_ref" => "L"} | Enum.map(1..9, fn _ -> %{"name" => "x"} end)
      ]

      %{removed: removed} = BodyPaths.drifted_paths(mock, samples)
      refute Map.has_key?(removed, "$.legacy_ref")
    end

    test "absent from all but with only 4 samples is not removed" do
      mock = %{"name" => "x", "legacy_ref" => "L"}
      samples = Enum.map(1..4, fn _ -> %{"name" => "x"} end)

      %{removed: removed} = BodyPaths.drifted_paths(mock, samples)
      refute Map.has_key?(removed, "$.legacy_ref")
    end
  end

  describe "drifted_paths/2 — map guard" do
    test "an object with more than 100 keys is reported as a single guarded path" do
      big = Map.new(1..101, fn i -> {"key#{i}", i} end)
      mock = %{"attributes" => %{}}
      samples = Enum.map(1..5, fn _ -> %{"attributes" => big} end)

      %{added: added, map_guarded: guarded} = BodyPaths.drifted_paths(mock, samples)

      assert "$.attributes" in guarded
      refute Enum.any?(Map.keys(added), &String.starts_with?(&1, "$.attributes."))
    end

    test "an object with exactly 100 keys is not guarded" do
      big = Map.new(1..100, fn i -> {"key#{i}", i} end)
      mock = %{"attributes" => %{}}
      samples = Enum.map(1..5, fn _ -> %{"attributes" => big} end)

      %{map_guarded: guarded} = BodyPaths.drifted_paths(mock, samples)
      assert guarded == []
    end

    test "an object with more than 9 digit-leading keys is guarded" do
      by_id = Map.new(1..10, fn i -> {"#{i}", %{"name" => "n#{i}"}} end)
      mock = %{"users" => %{}}
      samples = Enum.map(1..5, fn _ -> %{"users" => by_id} end)

      %{added: added, map_guarded: guarded} = BodyPaths.drifted_paths(mock, samples)

      assert "$.users" in guarded
      refute Enum.any?(Map.keys(added), &String.starts_with?(&1, "$.users."))
    end

    test "an object with more than 50 keys optional across samples is guarded" do
      # 60 keys present only in the first sample, one stable key everywhere.
      sample1 = %{"blob" => Map.new(1..60, fn i -> {"opt#{i}", i} end) |> Map.put("id", 1)}
      stable = %{"blob" => %{"id" => 1}}
      mock = %{"blob" => %{"id" => 1}}
      samples = [sample1 | Enum.map(1..5, fn _ -> stable end)]

      %{added: added, map_guarded: guarded} = BodyPaths.drifted_paths(mock, samples)

      assert "$.blob" in guarded
      refute Enum.any?(Map.keys(added), &String.starts_with?(&1, "$.blob."))
    end

    test "a small stable object is not guarded and reports per-key drift" do
      mock = %{"customer" => %{"name" => "x"}}
      samples = Enum.map(1..5, fn _ -> %{"customer" => %{"name" => "x", "vat_id" => "v"}} end)

      %{added: added, map_guarded: guarded} = BodyPaths.drifted_paths(mock, samples)

      assert guarded == []
      assert added["$.customer.vat_id"] == 5
    end
  end

  describe "volatile_paths/1" do
    test "a value-path differing between two samples is volatile" do
      samples = [
        %{"data" => %{"requestId" => "a", "name" => "x"}},
        %{"data" => %{"requestId" => "b", "name" => "x"}}
      ]

      volatile = BodyPaths.volatile_paths(samples)

      assert "$.data.requestId" in volatile
      refute "$.data.name" in volatile
    end

    test "a path whose value agrees across all samples is not volatile" do
      samples = Enum.map(1..3, fn _ -> %{"meta" => %{"version" => 3}} end)
      assert BodyPaths.volatile_paths(samples) == []
    end

    test "with fewer than 2 samples no volatility judgment is made" do
      assert BodyPaths.volatile_paths([%{"t" => 1}]) == []
      assert BodyPaths.volatile_paths([]) == []
    end

    test "a path present in only one of several samples is not judged volatile" do
      samples = [
        %{"a" => 1, "rare" => "x"},
        %{"a" => 1},
        %{"a" => 1}
      ]

      assert BodyPaths.volatile_paths(samples) == []
    end

    test "differing array element values are volatile under the collapsed path" do
      samples = [
        %{"items" => [%{"ts" => 1}]},
        %{"items" => [%{"ts" => 2}]}
      ]

      assert "$.items[].ts" in BodyPaths.volatile_paths(samples)
    end
  end
end
