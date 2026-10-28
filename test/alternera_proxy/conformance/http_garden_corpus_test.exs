defmodule AlterneraProxy.Conformance.HttpGardenCorpusTest do
  @moduledoc """
  The corpus is the suite's contract with its own history: a case id that
  changes silently breaks the run-to-run diff, and a payload that drifts
  from upstream's trophy stops measuring the bug it was chosen for.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance
  alias AlterneraProxy.Conformance.HttpGardenCorpus, as: Corpus

  describe "the corpus" do
    test "ids are unique" do
      ids = Enum.map(Corpus.cases(), & &1.id)
      assert length(ids) == length(Enum.uniq(ids))
    end

    test "every id is group-prefixed, so Conformance.case_section/1 groups it" do
      for kase <- Corpus.cases() do
        assert Conformance.case_section(kase.id) == kase.group,
               "#{kase.id} does not section to #{kase.group}"
      end
    end

    test "every case has a payload of at least one non-empty binary" do
      for kase <- Corpus.cases() do
        assert [_ | _] = kase.payload
        assert Enum.all?(kase.payload, &(is_binary(&1) and byte_size(&1) > 0)), kase.id
      end
    end

    test "the three groups are present and non-trivial" do
      groups = Enum.group_by(Corpus.cases(), & &1.group)

      assert map_size(groups) == 3
      # Upstream's transducer trophy list has 24 payloads (entry 8 carries none).
      assert length(groups["trophy"]) == 24
      assert length(groups["probe"]) > 5
      assert length(groups["ours"]) > 5
    end

    test "trophies carry upstream's own risk rating; the other groups do not" do
      for kase <- Corpus.cases() do
        case kase.group do
          "trophy" -> assert kase.risk in ~w(None Low Medium High), kase.id
          _other -> assert kase.risk == nil, kase.id
        end
      end
    end
  end

  describe "Host normalisation" do
    test "every case that claims normalisation names our site, and vice versa" do
      host = Corpus.host()

      for kase <- Corpus.cases(), kase.host_normalized do
        joined = Enum.join(kase.payload)

        assert joined =~ ~r/host:\s*#{Regex.escape(host)}(\r|\n)/i,
               "#{kase.id} is flagged host_normalized but does not carry Host: #{host}"
      end
    end

    test "the malformed-Host trophy keeps its bytes" do
      kase = Enum.find(Corpus.cases(), &(&1.id == "trophy/12-nul-in-host"))

      refute kase.host_normalized
      assert Enum.join(kase.payload) =~ "google.com"
      assert String.contains?(Enum.join(kase.payload), <<0>>)
    end

    test "no payload carries a leftover placeholder authority from upstream" do
      # These are the hosts upstream's trophies use; leaving one in place
      # would make the case measure vhost routing (421) instead of parsing.
      for kase <- Corpus.cases() do
        joined = Enum.join(kase.payload)

        for stale <- ["my-domain.cool", "Host: whatever", "host: whatever", "Host: fanout"] do
          refute String.contains?(joined, stale), "#{kase.id} still carries #{stale}"
        end
      end
    end
  end

  describe "payload fidelity to upstream's trophies" do
    test "the framing trophies carry the exact bytes the bug is about" do
      byte_check = %{
        "trophy/01-cl-0x10" => "Content-Length: 0x10",
        "trophy/03-cr-in-chunk-ext" => "2\r\r;a\r\n",
        "trophy/09-comma-chunked" => "Transfer-Encoding: ,chunked",
        "trophy/13-bare-lf-chunk-line" => "0123456789\n0\r\n",
        "trophy/19-signed-chunk-size" => "-0x0\r\n",
        "trophy/24-ws-chunk-size" => "           0\r\n",
        "trophy/25-te-te" => "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked"
      }

      by_id = Map.new(Corpus.cases(), &{&1.id, &1})

      for {id, bytes} <- byte_check do
        assert String.contains?(Enum.join(by_id[id].payload, ""), bytes),
               "#{id} lost the bytes it exists to send"
      end
    end

    test "the high-byte and NUL payloads carry raw bytes, not UTF-8 escapes" do
      by_id = Map.new(Corpus.cases(), &{&1.id, &1})

      # "\x85" in an Elixir string would be the UTF-8 encoding of U+0085
      # (0xC2 0x85), which is NOT the byte the trophy sends.
      assert String.contains?(
               Enum.join(by_id["trophy/06-high-byte-header-name"].payload),
               <<0x85>>
             )

      refute String.contains?(
               Enum.join(by_id["trophy/06-high-byte-header-name"].payload),
               <<0xC2, 0x85>>
             )

      assert String.contains?(Enum.join(by_id["trophy/20-nul-header-line"].payload), <<0>>)
    end

    test "the bare-LF trophy has no CRLF at all in its head" do
      kase = Enum.find(Corpus.cases(), &(&1.id == "trophy/16-bare-lf-head"))
      refute String.contains?(Enum.join(kase.payload), "\r\n")
    end

    test "the pipelining probe really is two requests" do
      kase = Enum.find(Corpus.cases(), &(&1.id == "probe/persistence"))
      assert length(kase.payload) == 2
    end
  end

  describe "select/3" do
    test "an empty selection is the whole corpus" do
      assert Corpus.select(Corpus.cases(), [], []) == Corpus.cases()
    end

    test "a group name selects the group" do
      selected = Corpus.select(Corpus.cases(), ["trophy"], [])

      assert selected != []
      assert Enum.all?(selected, &(&1.group == "trophy"))
    end

    test "a full id selects exactly one case" do
      assert [%{id: "ours/obs-fold"}] = Corpus.select(Corpus.cases(), ["ours/obs-fold"], [])
    end

    test "globs match within an id" do
      selected = Corpus.select(Corpus.cases(), ["ours/*chunk*"], [])

      assert length(selected) > 2
      assert Enum.all?(selected, &String.contains?(&1.id, "chunk"))
    end

    test "exclusion wins over inclusion" do
      selected = Corpus.select(Corpus.cases(), ["trophy"], ["trophy/01-cl-0x10"])

      refute Enum.any?(selected, &(&1.id == "trophy/01-cl-0x10"))
      assert Enum.any?(selected, &(&1.id == "trophy/09-comma-chunked"))
    end

    test "a glob is anchored, so a partial id does not match by accident" do
      assert Corpus.select(Corpus.cases(), ["trophy/01"], []) == []
    end

    test "an unmatched pattern selects nothing rather than everything" do
      assert Corpus.select(Corpus.cases(), ["nonsense"], []) == []
    end
  end

  describe "to_json/1" do
    test "payloads survive base64 exactly, including NUL and high bytes" do
      json = Corpus.to_json(Corpus.cases())
      by_id = Map.new(Corpus.cases(), &{&1.id, &1})

      for encoded <- json["cases"] do
        decoded = Enum.map(encoded["payload"], &Base.decode64!/1)
        assert decoded == by_id[encoded["id"]].payload
      end
    end

    test "the canary is carried and is a single boring request" do
      json = Corpus.to_json(Corpus.cases())

      assert [canary] = Enum.map(json["canary"], &Base.decode64!/1)
      assert canary == "GET / HTTP/1.1\r\nHost: #{Corpus.host()}\r\n\r\n"
    end

    test "the host the corpus was authored against is carried to the driver" do
      assert Corpus.to_json(Corpus.cases())["host"] == Corpus.host()
    end
  end
end
