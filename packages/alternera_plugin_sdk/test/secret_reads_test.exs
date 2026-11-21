defmodule AlterneraProxy.Plugin.Provisional.SecretReadsTest do
  @moduledoc """
  `Provisional.SecretReads`: what a script run read from secret stores, and
  the scrubbing and withholding the Script step keeps through it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Provisional.SecretReads

  @placeholder "[secret store value]"
  @overflow "the message is withheld: it may hold values read from a secret store"
  @withheld "the script failed after it read from a secret store, so its message is withheld"

  describe "new/0 and note/2" do
    test "a new run has read nothing" do
      reads = SecretReads.new()
      refute SecretReads.read?(reads)
      assert SecretReads.texts(reads) == MapSet.new()
    end

    test "a note marks the run, even for a value with no text to collect" do
      reads = SecretReads.note(SecretReads.new(), 42)
      assert SecretReads.read?(reads)
      assert SecretReads.texts(reads) == MapSet.new()
    end

    test "collects strings of at least 4 bytes at any depth, and object keys" do
      value = %{
        "token" => "abcd",
        "short" => "abc",
        "n" => 12_345,
        "ok" => true,
        "nested" => [%{"deep" => "s3cret"}, "list-item"]
      }

      assert SecretReads.texts(SecretReads.note(SecretReads.new(), value)) ==
               MapSet.new(["token", "short", "abcd", "nested", "deep", "s3cret", "list-item"])
    end

    test "reads the keys and values of a Jason.OrderedObject" do
      value = %Jason.OrderedObject{values: [{"alpha", "beta-value"}, {"ab", "cd"}]}

      assert SecretReads.texts(SecretReads.note(SecretReads.new(), value)) ==
               MapSet.new(["alpha", "beta-value"])
    end

    test "counts bytes, not characters" do
      assert SecretReads.texts(SecretReads.note(SecretReads.new(), "åäö")) == MapSet.new(["åäö"])
    end

    test "collects across notes" do
      reads = SecretReads.new() |> SecretReads.note("first") |> SecretReads.note(["second"])
      assert SecretReads.texts(reads) == MapSet.new(["first", "second"])
    end

    test "keeps 1,000 texts and overflows past them, for good" do
      thousand = Enum.map(1..1000, &"text-#{&1}")
      reads = SecretReads.note(SecretReads.new(), thousand)
      assert MapSet.size(SecretReads.texts(reads)) == 1000

      reads = SecretReads.note(reads, "one-more")
      assert SecretReads.texts(reads) == :overflow
      assert SecretReads.read?(reads)

      assert SecretReads.texts(SecretReads.note(reads, "after")) == :overflow
    end
  end

  describe "note/4" do
    test "notes a value from a store marked secret" do
      AlterneraProxy.Plugin.Test.secret_store("t-1", "vault")
      reads = SecretReads.note(SecretReads.new(), "t-1", "vault", "s3cret")
      assert SecretReads.read?(reads)
      assert SecretReads.texts(reads) == MapSet.new(["s3cret"])
    end

    test "leaves the state as it was for a store not marked secret" do
      AlterneraProxy.Plugin.Test.secret_store("t-1", "vault")
      assert SecretReads.note(SecretReads.new(), "t-1", "plain", "s3cret") == SecretReads.new()
      assert SecretReads.note(SecretReads.new(), "t-2", "vault", "s3cret") == SecretReads.new()
    end
  end

  describe "scrub/2" do
    test "leaves a message as it is when the run read nothing" do
      assert SecretReads.scrub("token abcd refused", SecretReads.new()) == "token abcd refused"
    end

    test "replaces each text, the longest where two overlap" do
      reads = SecretReads.note(SecretReads.new(), ["abcd", "abcdefgh"])

      assert SecretReads.scrub("got abcdefgh and abcd", reads) ==
               "got #{@placeholder} and #{@placeholder}"
    end

    test "takes the texts as texts/1 gave them" do
      texts = SecretReads.texts(SecretReads.note(SecretReads.new(), "abcd"))
      assert SecretReads.scrub("x abcd y", texts) == "x #{@placeholder} y"
    end

    test "withholds the whole message after an overflow, whatever it is" do
      assert SecretReads.scrub("anything", :overflow) == @overflow
      assert SecretReads.scrub(nil, :overflow) == @overflow
    end
  end

  describe "scrub_type/2" do
    test "keeps a type that holds no text" do
      reads = SecretReads.note(SecretReads.new(), "abcd")
      assert SecretReads.scrub_type("not_found", reads) == "not_found"
    end

    test "is failed when the type holds a text" do
      reads = SecretReads.note(SecretReads.new(), "abcd")
      assert SecretReads.scrub_type("bad_abcd_type", reads) == "failed"
      assert SecretReads.scrub_type("bad_abcd_type", SecretReads.texts(reads)) == "failed"
    end

    test "is failed after an overflow, whatever the type is" do
      assert SecretReads.scrub_type("not_found", :overflow) == "failed"
      assert SecretReads.scrub_type(nil, :overflow) == "failed"
    end
  end

  describe "withhold/2" do
    test "keeps the message when the run read no secret" do
      assert SecretReads.withhold("boom", SecretReads.new()) == "boom"
    end

    test "withholds it after a secret read" do
      assert SecretReads.withhold("boom", SecretReads.note(SecretReads.new(), 1)) == @withheld
    end
  end

  test "placeholder/0" do
    assert SecretReads.placeholder() == @placeholder
  end
end
