defmodule AlterneraProxy.Plugin.Editor.PutSettingTest do
  @moduledoc """
  `Plugin.Editor.put_text/3` and `put_number/3`, the editor contract's
  helpers that write a typed field into a step's settings (the Throttle,
  Circuit breaker and Response cache editors use them).
  """
  use ExUnit.Case, async: true

  import AlterneraProxy.Plugin.Editor, only: [put_number: 3, put_text: 3]

  describe "put_text/3" do
    test "keeps the text trimmed" do
      assert put_text(%{}, "name", "  erp ") == %{"name" => "erp"}
    end

    test "leaves a blank field out, so it falls back to its default" do
      assert put_text(%{"name" => "erp", "other" => 1}, "name", "  ") == %{"other" => 1}
      assert put_text(%{}, "name", "") == %{}
    end
  end

  describe "put_number/3" do
    test "keeps an integer as one" do
      assert put_number(%{}, "ttl", " 60") == %{"ttl" => 60}
      assert put_number(%{}, "ttl", "-3") == %{"ttl" => -3}
    end

    test "keeps anything else as typed, for the save to refuse by name" do
      assert put_number(%{}, "ttl", "6O") == %{"ttl" => "6O"}
      assert put_number(%{}, "ttl", "1.5") == %{"ttl" => "1.5"}
    end

    test "leaves a blank field out" do
      assert put_number(%{"ttl" => 60}, "ttl", " ") == %{}
    end
  end
end
