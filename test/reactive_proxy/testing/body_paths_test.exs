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

  describe "drifted_paths/2 — evidence denominator is the observed parent container" do
    test "an empty collection says nothing about its element shape" do
      mock = %{"value" => [%{"id" => "1", "name" => "x"}]}
      samples = Enum.map(1..7, fn _ -> %{"value" => []} end)

      %{removed: removed, observed: observed} = BodyPaths.drifted_paths(mock, samples)
      assert removed == %{}
      assert observed["$.value"] == 7
      assert observed["$.value[].id"] == 0
    end

    test "only samples with a non-empty collection count against element paths" do
      mock = %{"value" => [%{"id" => "1", "legacy" => "L"}]}

      samples =
        Enum.map(1..5, fn i -> %{"value" => [%{"id" => "#{i}"}]} end) ++
          Enum.map(1..2, fn _ -> %{"value" => []} end)

      %{removed: removed, observed: observed} = BodyPaths.drifted_paths(mock, samples)
      assert removed == %{"$.value[].legacy" => 5}
      assert observed["$.value[].legacy"] == 5
    end

    test "four non-empty collections are not enough evidence of removal" do
      mock = %{"value" => [%{"id" => "1", "legacy" => "L"}]}

      samples =
        Enum.map(1..4, fn i -> %{"value" => [%{"id" => "#{i}"}]} end) ++
          Enum.map(1..6, fn _ -> %{"value" => []} end)

      %{removed: removed} = BodyPaths.drifted_paths(mock, samples)
      assert removed == %{}
    end

    test "a null object says nothing about its keys" do
      mock = %{"address" => %{"city" => "Malmö"}}
      samples = Enum.map(1..6, fn _ -> %{"address" => nil} end)

      %{removed: removed} = BodyPaths.drifted_paths(mock, samples)
      assert removed == %{}
    end

    test "a container that itself disappears is reported once, not per child" do
      mock = %{"value" => [%{"id" => "1"}], "name" => "x"}
      samples = Enum.map(1..6, fn _ -> %{"name" => "x"} end)

      %{removed: removed} = BodyPaths.drifted_paths(mock, samples)
      assert removed == %{"$.value" => 6}
    end

    test "added share is measured against samples that carried the parent" do
      mock = %{"value" => [%{"id" => "1"}]}

      samples =
        Enum.map(1..3, fn i -> %{"value" => [%{"id" => "#{i}", "extra" => true}]} end) ++
          Enum.map(1..17, fn _ -> %{"value" => []} end)

      %{added: added, observed: observed} = BodyPaths.drifted_paths(mock, samples)
      assert added == %{"$.value[].extra" => 3}
      assert observed["$.value[].extra"] == 3
    end

    test "a parent that changed type is a witness, not missing evidence" do
      mock = %{"address" => %{"city" => "Malmö"}}
      samples = Enum.map(1..6, fn _ -> %{"address" => "Malmö, SE"} end)

      %{removed: removed} = BodyPaths.drifted_paths(mock, samples)
      assert removed == %{"$.address.city" => 6}
    end

    test "an object where the mock had an array witnesses the element paths" do
      mock = %{"value" => [%{"id" => "1"}]}
      samples = Enum.map(1..5, fn _ -> %{"value" => %{"total" => 0}} end)

      %{removed: removed, added: added} = BodyPaths.drifted_paths(mock, samples)
      assert removed == %{"$.value[].id" => 5}
      assert added == %{"$.value.total" => 5}
    end

    test "a dotted key colliding with a nested key gives the same verdict in any order" do
      mock = %{}

      nested = [%{"a" => %{"b" => 1}}]
      dotted = List.duplicate(%{"a.b" => 1}, 2)
      empty = List.duplicate(%{"a" => %{}}, 13)

      forwards = BodyPaths.drifted_paths(mock, nested ++ dotted ++ empty)
      backwards = BodyPaths.drifted_paths(mock, empty ++ dotted ++ nested)

      assert forwards == backwards
      # Majority parent is `$` (2 dotted vs 1 nested) → 3 of 16 → below 20 %.
      refute Map.has_key?(forwards.added, "$.a.b")
      assert forwards.added == %{"$.a" => 14}
    end

    test "the mock's own parent wins a collision" do
      mock = %{"a" => %{"b" => 1}}
      samples = List.duplicate(%{"a.b" => 1}, 5) ++ List.duplicate(%{"a" => %{}}, 5)

      %{removed: removed, observed: observed} = BodyPaths.drifted_paths(mock, samples)
      # Parent `$.a` is witnessed by the 5 `{"a": {}}` samples only, and none
      # of those carry the nested key — but 5 dotted samples DO carry the
      # path string, so it is present, not removed.
      assert observed["$.a.b"] == 5
      assert removed == %{}
    end

    test "top-level paths are observed in every object sample" do
      mock = %{"name" => "x", "legacy_ref" => "L"}
      samples = Enum.map(1..5, fn _ -> %{"name" => "x"} end)

      %{observed: observed} = BodyPaths.drifted_paths(mock, samples)
      assert observed["$.legacy_ref"] == 5
      assert observed["$.name"] == 5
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
