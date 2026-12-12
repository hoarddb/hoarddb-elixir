# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Boeger IT Sh.p.k
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

defmodule Hoarddb.Conformance.TrustTest do
  @moduledoc """
  The trust layer: the fingerprint of a server key and the `known_servers` file.

  Every test of the layer lives in this module so the step's check,
  `mix test --only trust`, selects all of them. The five data tests replay the 113
  rows of `trust-vectors/v1.json`; the rest pin the parts a corpus of pure text
  cannot reach: the two named keys, a pin one character off, and the store wired
  to a real file.

  Each replayed row is registered as run by the test that replays it, so a group
  that loses rows, or a row that arrives with no test to replay it, fails here
  instead of passing as a bigger number.
  """

  use ExUnit.Case, async: true

  @moduletag :trust

  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata
  alias Hoarddb.Trust.Fingerprint
  alias Hoarddb.Trust.KnownServers
  alias Hoarddb.Trust.KnownServers.Lookup
  alias Hoarddb.Trust.KnownServers.PathFacts

  @vector_file "trust-vectors/v1.json"
  @default_port 7433

  # The row counts of the corpus this driver was built against. A shrunk corpus must
  # fail here rather than pass quietly, which is what a group that lost its rows
  # would otherwise do: simply run nothing.
  @group_rows %{
    "canonical" => 43,
    "lookup" => 9,
    "parse" => 29,
    "safety" => 21,
    "save" => 11
  }

  # The test that replays each group, by the name ExUnit runs it under. The registry
  # below and the tests are one thing: a row mapped to a test that no longer exists
  # is a row nobody replays.
  @run_by %{
    "canonical" => "CanonicalAddresses",
    "parse" => "FileTextLoads",
    "lookup" => "LookupsMatchTheRecordedKey",
    "safety" => "PathSafetyRefusals",
    "save" => "SavesRewriteTheFile"
  }

  test "TheCorpusHasEveryRow" do
    groups = vectors() |> Enum.map(& &1["group"]) |> Enum.uniq() |> Enum.sort()

    assert groups == Enum.sort(Map.keys(@group_rows)),
           "the corpus has the groups #{inspect(groups)}, this driver knows " <>
             "#{inspect(Enum.sort(Map.keys(@group_rows)))}. Fix: replay a new group in this " <>
             "module, or hold its rows by a rule."

    for {group, expected} <- @group_rows do
      assert length(group_rows(group)) == expected,
             "the #{inspect(group)} group has #{length(group_rows(group))} rows, the corpus " <>
               "this driver was built against has #{expected}."
    end

    assert length(vectors()) == 113,
           "the corpus has #{length(vectors())} rows, the driver was built against 113."

    held = registry()

    keys = Enum.map(vectors(), &row_key/1)

    assert Held.uncovered(held, keys) == [],
           "these rows are neither run nor held: #{inspect(Held.uncovered(held, keys))}."

    catalogue_keys =
      Corpus.rows()
      |> Enum.filter(&(&1.file == @vector_file))
      |> Enum.map(& &1.key)

    assert Enum.sort(catalogue_keys) == Enum.sort(keys),
           "the catalogue of dispositions lists #{inspect(Enum.sort(catalogue_keys))} for " <>
             "#{@vector_file}, the file holds #{inspect(Enum.sort(keys))}. Fix: enumerate every " <>
             "row in Hoarddb.Conformance.Corpus."
  end

  test "FingerprintsAreOfTheRawPublicKey" do
    keys = Map.fetch!(corpus(), "keys")

    assert map_size(keys) == 2, "the corpus names #{map_size(keys)} keys, it names two."

    for {name, key} <- keys do
      public_key = Hex.to_bytes(key["hex"])
      expected = key["fingerprint"]

      assert byte_size(public_key) == Fingerprint.public_key_size(),
             "key #{inspect(name)} is #{byte_size(public_key)} bytes, an ed25519 key is " <>
               "#{Fingerprint.public_key_size()}."

      actual = Fingerprint.of(public_key)

      assert actual == expected,
             "key #{inspect(name)}: Fingerprint.of/1 is #{inspect(actual)}, the corpus says " <>
               "#{inspect(expected)}."

      assert Fingerprint.parse(expected) == expected,
             "Fingerprint.parse/1 changed the canonical form #{inspect(expected)}."

      assert Fingerprint.parse(String.upcase(expected)) == expected,
             "Fingerprint.parse/1 did not canonicalise the upper-case spelling of #{inspect(expected)}."

      assert Fingerprint.matches?(String.upcase(expected), public_key),
             "key #{inspect(name)}: an upper-case pin of its own fingerprint did not match."
    end

    first = keys |> Map.fetch!("a") |> Map.fetch!("hex") |> Hex.to_bytes()
    second = keys |> Map.fetch!("b") |> Map.fetch!("fingerprint")

    refute Fingerprint.matches?(second, first),
           "the fingerprint of key b matched key a: a pin must name the key it is compared with."

    assert_raise ArgumentError, fn -> Fingerprint.of(binary_part(first, 0, 31)) end
  end

  # A pin is compared whole. The corpus's two keys differ in their second hex
  # character, so a comparison shortened to a prefix would still pass every row; a
  # pin that names this key but for its last character must not match, or a typo
  # becomes a trust decision.
  test "APinThatDiffersInItsLastCharacterDoesNotMatch" do
    public_key = key_bytes("a")
    fingerprint = Fingerprint.of(public_key)
    last = String.at(fingerprint, -1)
    near_miss = String.slice(fingerprint, 0, byte_size(fingerprint) - 1) <> flip(last)

    assert near_miss != fingerprint
    assert Fingerprint.matches?(fingerprint, public_key)

    refute Fingerprint.matches?(near_miss, public_key),
           "a pin one character off, #{inspect(near_miss)}, matched its key #{inspect(fingerprint)}."
  end

  test "CanonicalAddresses" do
    rows = group_rows("canonical")
    assert length(rows) == @group_rows["canonical"]

    for {name, row} <- rows do
      address = row["input"]

      if row["refused"] == true do
        assert {:error, message} = KnownServers.canonical_address(address)

        assert message_has_fix?(message),
               "row #{inspect(name)}: the refusal of #{inspect(address)} is #{inspect(message)}, " <>
                 "which does not name the fix."
      else
        expected = row["canonical"]

        assert {:ok, actual} = KnownServers.canonical_address(address)

        assert actual == expected,
               "row #{inspect(name)}: #{inspect(address)} canonicalises to #{inspect(actual)}, " <>
                 "the corpus says #{inspect(expected)}."
      end
    end
  end

  test "FileTextLoads" do
    rows = group_rows("parse")
    assert length(rows) == @group_rows["parse"]

    for {name, row} <- rows do
      text = Map.fetch!(row, "file_text")

      case Map.fetch(row, "error_contains") do
        {:ok, wanted} ->
          assert {:error, message} = KnownServers.parse_text(text, "known_servers")

          for fragment <- wanted do
            assert String.contains?(message, fragment),
                   "row #{inspect(name)}: the refusal is #{inspect(message)}, which does not " <>
                     "name #{inspect(fragment)}."
          end

          assert message_has_fix?(message),
                 "row #{inspect(name)}: the refusal is #{inspect(message)}, which does not name the fix."

        :error ->
          expected = row["entries"]

          assert {:ok, entries} = KnownServers.parse_text(text, "known_servers")

          assert entries == expected,
                 "row #{inspect(name)}: the text loads to #{inspect(entries)}, the corpus says " <>
                   "#{inspect(expected)}."
      end
    end
  end

  test "LookupsMatchTheRecordedKey" do
    rows = group_rows("lookup")
    assert length(rows) == @group_rows["lookup"]

    for {name, row} <- rows do
      assert {:ok, store} = KnownServers.from_text(row["file_text"], "known_servers")
      presented = Hex.to_bytes(row["presented_key"])

      assert {:ok, lookup} = KnownServers.lookup(store, row["host"], presented)

      expected = String.to_atom(row["expect"])

      assert lookup.match == expected,
             "row #{inspect(name)}: looking #{inspect(row["host"])} up found " <>
               "#{inspect(lookup.match)}, the corpus says #{inspect(row["expect"])}."

      case expected do
        :known ->
          assert lookup.recorded_fingerprint == Fingerprint.of(presented),
                 "row #{inspect(name)}: the recorded fingerprint is " <>
                   "#{inspect(lookup.recorded_fingerprint)}."

        :unknown ->
          assert lookup.recorded_fingerprint == nil,
                 "row #{inspect(name)}: a first sight named a recorded fingerprint " <>
                   "#{inspect(lookup.recorded_fingerprint)}."

        :changed ->
          assert lookup.recorded_fingerprint == row["recorded_fingerprint"],
                 "row #{inspect(name)}: the recorded fingerprint is " <>
                   "#{inspect(lookup.recorded_fingerprint)}, the corpus says " <>
                   "#{inspect(row["recorded_fingerprint"])}."

          assert lookup.presented_fingerprint == row["presented_fingerprint"],
                 "row #{inspect(name)}: the presented fingerprint is " <>
                   "#{inspect(lookup.presented_fingerprint)}, the corpus says " <>
                   "#{inspect(row["presented_fingerprint"])}."
      end
    end
  end

  test "PathSafetyRefusals" do
    rows = group_rows("safety")
    assert length(rows) == @group_rows["safety"]

    for {name, row} <- rows do
      facts = facts_of(row)

      if row["expect"] == "accept" do
        assert KnownServers.check_trust_path(facts) == :ok,
               "row #{inspect(name)}: the path was refused: " <>
                 inspect(KnownServers.check_trust_path(facts))
      else
        assert {:error, message} = KnownServers.check_trust_path(facts)

        for fragment <- row["error_contains"] do
          assert String.contains?(message, fragment),
                 "row #{inspect(name)}: the refusal is #{inspect(message)}, which does not name " <>
                   "#{inspect(fragment)}."
        end

        assert message_has_fix?(message),
               "row #{inspect(name)}: the refusal is #{inspect(message)}, which does not name the fix."
      end
    end
  end

  test "SavesRewriteTheFile" do
    rows = group_rows("save")
    assert length(rows) == @group_rows["save"]

    for {name, row} <- rows do
      text = Map.get(row, "file_text")
      host = row["host"]
      key = Hex.to_bytes(row["key"])
      action = action_of(row["action"], name)

      case Map.fetch(row, "error_contains") do
        {:ok, wanted} ->
          assert {:error, message} =
                   KnownServers.save_text(text, action, host, key, "known_servers")

          for fragment <- wanted do
            assert String.contains?(message, fragment),
                   "row #{inspect(name)}: the refusal is #{inspect(message)}, which does not name " <>
                     "#{inspect(fragment)}."
          end

          assert message_has_fix?(message),
                 "row #{inspect(name)}: the refusal is #{inspect(message)}, which does not name the fix."

        :error ->
          expected = row["result_text"]

          assert {:ok, actual} = KnownServers.save_text(text, action, host, key, "known_servers")

          assert actual == expected,
                 "row #{inspect(name)}: the save produced #{inspect(actual)}, the corpus says " <>
                   "#{inspect(expected)}."

          assert {:ok, _entries} = KnownServers.parse_text(actual, "known_servers"),
                 "row #{inspect(name)}: the saved text no longer loads."
      end
    end
  end

  # The four rules of the corpus wired into a store that reads and writes a real
  # file: the leg the vectors cannot carry, and the one a caller actually meets.
  test "TheStoreReadsTrustsAndReplacesARealFile" do
    directory = Path.join(System.tmp_dir!(), "hoarddb-trust-#{unique_suffix()}")
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    path = Path.join(directory, "known_servers")
    first = key_bytes("a")
    second = key_bytes("b")

    # A missing file is an empty store, and the first save writes one line, mode 0600.
    assert {:ok, store} = KnownServers.open(path)
    assert store.entries == %{}

    assert {:ok, %Lookup{match: :unknown}} =
             KnownServers.lookup(store, "DB.Internal.:07433", first)

    assert {:ok, trusted} = KnownServers.trust(store, "DB.Internal.:07433", first)

    assert File.read!(path) == "db.internal:#{@default_port} #{Hex.from_bytes(first)}\n",
           "the first save wrote #{inspect(File.read!(path))}."

    assert file_mode(path) == 0o600,
           "a new known_servers file is mode #{Integer.to_string(file_mode(path), 8)}, want 600."

    assert trusted.entries == %{"db.internal:7433" => Hex.from_bytes(first)}

    # A reopened store knows the server, and trusting the same key again is a no-op.
    assert {:ok, reopened} = KnownServers.open(path)
    assert {:ok, %Lookup{match: :known}} = KnownServers.lookup(reopened, "db.internal", first)
    assert {:ok, _unchanged} = KnownServers.trust(reopened, "db.internal", first)
    assert File.read!(path) == "db.internal:#{@default_port} #{Hex.from_bytes(first)}\n"

    # A changed key is refused with both fingerprints, and the file is unchanged.
    assert {:error, message} = KnownServers.trust(reopened, "db.internal", second)
    assert String.contains?(message, Fingerprint.of(first))
    assert String.contains?(message, Fingerprint.of(second))
    assert File.read!(path) == "db.internal:#{@default_port} #{Hex.from_bytes(first)}\n"

    # Accepting the new key rewrites the line in place.
    assert {:ok, _replaced} = KnownServers.replace(reopened, "db.internal", second)
    assert File.read!(path) == "db.internal:#{@default_port} #{Hex.from_bytes(second)}\n"
    assert {:ok, after_replace} = KnownServers.open(path)

    assert {:ok, %Lookup{match: :known}} =
             KnownServers.lookup(after_replace, "db.internal", second)

    # A store in a directory that does not exist yet creates that directory mode
    # 0700, whatever the umask, and the file inside it mode 0600.
    fresh_directory = Path.join(directory, "fresh")
    fresh_path = Path.join(fresh_directory, "known_servers")
    assert {:ok, fresh} = KnownServers.open(fresh_path)
    assert fresh.entries == %{}
    assert {:ok, _trusted_fresh} = KnownServers.trust(fresh, "db.internal", first)
    assert file_mode(fresh_directory) == 0o700
    assert file_mode(fresh_path) == 0o600

    # A world-writable store is refused before it is read.
    File.chmod!(path, 0o666)
    assert {:error, writable} = KnownServers.open(path)
    assert String.contains?(writable, "chmod 600")

    # A store reached through a symbolic link is refused, whatever it points to.
    File.chmod!(path, 0o600)
    link = Path.join(directory, "linked_known_servers")
    File.ln_s!(path, link)
    assert {:error, linked} = KnownServers.open(link)
    assert String.contains?(linked, "symbolic link")
  end

  test "AFingerprintRefusalNamesTheExpectedShape" do
    for refused <- [
          "9a92d2b54a9a5402de3e65a07a5cb12a8dc6758bd8e8c2ec459563d6b2c081c4",
          "SHA256:abc",
          "MD5:9a92d2b54a9a5402de3e65a07a5cb12a8dc6758bd8e8c2ec459563d6b2c081c4",
          ""
        ] do
      error = assert_raise ArgumentError, fn -> Fingerprint.parse(refused) end

      assert String.contains?(Exception.message(error), "SHA256:"),
             "the refusal of #{inspect(refused)} is #{inspect(Exception.message(error))}, which " <>
               "does not name the SHA256: form."
    end
  end

  # Every row of the trust file registered as run by the test that replays it. The
  # registry is rebuilt here rather than shared because the catalogue of every
  # corpus file lands in E11; this step owns only its own 113 rows.
  defp registry do
    Enum.reduce(vectors(), Held.new(), fn row, held ->
      group = Map.fetch!(row, "group")

      test_name =
        Map.get(@run_by, group) ||
          flunk("group #{inspect(group)} of #{@vector_file} has no test. Fix: map it in @run_by.")

      Held.run(held, row_key(row), test_name)
    end)
  end

  defp corpus, do: Testdata.load(@vector_file)

  defp vectors do
    case Map.fetch(corpus(), "vectors") do
      {:ok, vectors} when is_list(vectors) ->
        vectors

      other ->
        flunk("#{@vector_file} does not hold a vectors list, it holds #{inspect(other)}.")
    end
  end

  defp group_rows(group), do: for(row <- vectors(), row["group"] == group, do: {row["name"], row})

  defp row_key(row), do: "#{@vector_file}:#{row["name"]}"

  defp key_bytes(named) do
    keys = Map.fetch!(corpus(), "keys")
    keys |> Map.fetch!(named) |> Map.fetch!("hex") |> Hex.to_bytes()
  end

  defp flip("0"), do: "1"
  defp flip(_digit), do: "0"

  defp action_of("append", _name), do: :append
  defp action_of("replace", _name), do: :replace

  defp action_of(action, name) do
    flunk(
      "row #{inspect(name)} asks for the action #{inspect(action)}, which this test does not know."
    )
  end

  defp facts_of(row) do
    %PathFacts{
      path: "/home/ada/.hoarddb/known_servers",
      directory?: row["target"] == "directory",
      symlink?: Map.get(row, "symlink", false),
      kind: kind_of(row["kind"]),
      mode: String.to_integer(row["mode"], 8),
      owner_uid: owner_of(row["owner"]),
      current_uid: 1000
    }
  end

  defp kind_of("regular"), do: :regular
  defp kind_of("directory"), do: :directory
  defp kind_of(_other), do: :other

  defp owner_of("self"), do: 1000
  defp owner_of("root"), do: 0
  defp owner_of(_other), do: 4321

  defp message_has_fix?(message) when is_binary(message), do: String.contains?(message, "Fix:")

  describe "the order of the trust rules" do
    alias Hoarddb.Trust.Policy

    @pin "SHA256:" <> String.duplicate("a", 64)

    test "a pin wins over a known-servers file and over insecure" do
      assert {:ok, %Policy{mode: {:pins, [@pin]}}} =
               Policy.from_options("h:7433", fingerprint: @pin, insecure: true)

      assert {:ok, %Policy{mode: {:pins, [@pin]}}} =
               Policy.from_options("h:7433", fingerprint: @pin, known_servers: "/some/file")
    end

    test "a known-servers file wins over insecure" do
      assert {:ok, %Policy{mode: {:known_servers, "/some/file"}}} =
               Policy.from_options("h:7433", known_servers: "/some/file", insecure: true)
    end
  end

  defp file_mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp unique_suffix, do: "#{System.unique_integer([:positive])}-#{System.pid()}"
end
