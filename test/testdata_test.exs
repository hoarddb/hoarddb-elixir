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

defmodule Hoarddb.Conformance.TestdataTest do
  @moduledoc """
  The vector layer itself: the corpus root, exact integers and strict hex.

  Tagged `:testdata`, which is the step's check (`mix test --only testdata`).
  """

  use ExUnit.Case, async: true

  @moduletag :testdata

  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata

  test "TestdataRootIsFound" do
    root = Testdata.root()

    assert File.dir?(root), "Testdata.root() is #{inspect(root)}, which is not a directory."

    assert File.dir?(Path.join(root, "driver-vectors")),
           "Testdata.root() is #{inspect(root)}, which holds no driver-vectors directory."

    assert File.regular?(Testdata.path("driver-vectors/ring-inputs.json")),
           "Testdata.path/1 did not find driver-vectors/ring-inputs.json under #{inspect(root)}."

    assert is_map(Testdata.load("bson-vectors/v1.json")),
           "Testdata.load/1 read bson-vectors/v1.json as something other than one JSON object."

    files = Testdata.files()

    for expected <- [
          "bson-vectors/v1.json",
          "driver-vectors/ring-inputs.json",
          "trust-vectors/v1.json"
        ] do
      assert expected in files,
             "Testdata.files/0 does not list #{expected}; it lists #{inspect(files)}."
    end

    for file <- files do
      assert is_map(Testdata.load(file)),
             "Testdata.load/1 did not read #{file} as one JSON object."
    end
  end

  test "LargeIntegersStayExact" do
    body = File.read!(Testdata.path("driver-vectors/ring-inputs.json"))
    bucket_ids = bucket_ids(Testdata.load("driver-vectors/ring-inputs.json"))

    assert bucket_ids != [],
           "driver-vectors/ring-inputs.json carries no bucket_id to hold to its digits."

    for bucket_id <- bucket_ids do
      assert is_integer(bucket_id),
             "a bucket_id decoded as #{inspect(bucket_id)}: a 19-digit id must stay an integer, never a float."

      text = Integer.to_string(bucket_id)

      assert String.length(text) == 19,
             "bucket_id #{text} has #{String.length(text)} digits, not 19."

      assert body =~ text,
             "bucket_id #{text} does not appear in the file's own text, so decoding changed its digits."

      written = IO.iodata_to_binary(:json.encode(%{"bucket_id" => bucket_id}))

      assert written == ~s({"bucket_id":#{text}}),
             "bucket_id #{text} was written as #{written}, not as its own digits."

      assert :json.decode(written)["bucket_id"] == bucket_id,
             "bucket_id #{text} did not survive a second decode."
    end
  end

  test "HexRoundTripsAndRefusesBadInput" do
    assert Hex.to_bytes("00ff10aB") == <<0x00, 0xFF, 0x10, 0xAB>>
    assert Hex.from_bytes(<<0x00, 0xFF, 0x10, 0xAB>>) == "00ff10ab"
    assert Hex.from_bytes(<<>>) == ""
    assert Hex.to_bytes("") == <<>>

    for row <- Testdata.load("driver-vectors/ring-inputs.json")["rows"] do
      payload_hex = row["payload_hex"]

      assert is_binary(payload_hex),
             "a ring input row has no payload_hex string: #{inspect(row)}."

      assert Hex.from_bytes(Hex.to_bytes(payload_hex)) == payload_hex,
             "payload_hex #{payload_hex} did not survive hex decoding and re-encoding."
    end

    odd = assert_raise(ArgumentError, fn -> Hex.to_bytes("abc") end)

    assert odd.message =~ "odd",
           "an odd-length hex string was refused with #{inspect(odd.message)}."

    not_hex = assert_raise(ArgumentError, fn -> Hex.to_bytes("0g") end)

    assert not_hex.message =~ "position 1",
           "a non-hex digit was refused without naming its position: #{inspect(not_hex.message)}."
  end

  test "RegistryRefusesAmbiguousDispositions" do
    run_row = "driver-vectors/ring-inputs.json:ring list one bucket"
    held_row = "uri-vectors/v1.json:parse a connection uri"
    unknown_row = "uri-vectors/v1.json:a row nobody decided about"

    registry =
      Held.new()
      |> Held.rule("uri-phase-2", "The URI vectors are phase 2 (spec section 1).", 1)
      |> Held.run(run_row, "TestdataRootIsFound")

    registry = Held.hold(registry, held_row, Held.rule(registry, "uri-phase-2"))

    assert Held.uncovered(registry, [run_row, held_row]) == [],
           "a row that is run and a row that is held were both reported as uncovered."

    assert Held.uncovered(registry, [run_row, run_row, held_row, unknown_row]) == [unknown_row],
           "uncovered/2 did not report exactly the undecided row once, in the order given."

    assert Held.held_count(registry, "uri-phase-2") == 1,
           "the rule \"uri-phase-2\" does not count the one row it holds."

    duplicate_rule =
      assert_raise(ArgumentError, fn ->
        Held.rule(registry, "uri-phase-2", "A second reason for the same name.", 2)
      end)

    assert duplicate_rule.message =~ "uri-phase-2",
           "a rule registered twice was refused without naming it: " <>
             inspect(duplicate_rule.message)

    unregistered =
      assert_raise(ArgumentError, fn ->
        Held.hold(registry, unknown_row, %Held.Rule{
          name: "uri-phase-3",
          reason: "A rule nobody registered.",
          row_count: 1
        })
      end)

    assert unregistered.message =~ "uri-phase-3",
           "a hold citing an unregistered rule was refused without naming it: " <>
             inspect(unregistered.message)

    run_twice = assert_raise(ArgumentError, fn -> Held.run(registry, run_row, "AnotherTest") end)

    assert run_twice.message =~ run_row,
           "a row disposed of twice was refused without naming it: " <> inspect(run_twice.message)

    blank_reason =
      assert_raise(ArgumentError, fn -> Held.rule(Held.new(), "uri-phase-2", " ", 1) end)

    assert blank_reason.message =~ "uri-phase-2",
           "a rule with no reason was refused without naming it: " <>
             inspect(blank_reason.message)
  end

  defp bucket_ids(value) when is_map(value) do
    Enum.flat_map(value, fn
      {"bucket_id", bucket_id} -> [bucket_id]
      {_key, child} -> bucket_ids(child)
    end)
  end

  defp bucket_ids(value) when is_list(value), do: Enum.flat_map(value, &bucket_ids/1)

  defp bucket_ids(_value), do: []
end

defmodule Hoarddb.Conformance.RunOrHeldTest do
  @moduledoc """
  The corpus-wide gate: every row of every vector file is run by a named test or
  held by a registered rule with a reason and the row count it holds.

  Tagged `:run_or_held`, not `:testdata`: it stays red until the catalogue of
  dispositions lands (step E11), and `test/test_helper.exs` keeps it out of the
  default run until then.
  """

  use ExUnit.Case, async: true

  @moduletag :run_or_held

  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Testdata

  @rows_per_file %{
    "bson-vectors/v1.json" => 196,
    "driver-vectors/consume-constants.json" => 11,
    "driver-vectors/ring-constants.json" => 224,
    "driver-vectors/ring-inputs.json" => 195,
    "driver-vectors/ring-routing.json" => 78,
    "driver-vectors/scram-argon2id.json" => 16,
    "driver-vectors/server-limits.json" => 13,
    "driver-vectors/v1.json" => 329,
    "trust-vectors/v1.json" => 113,
    "uri-vectors/v1.json" => 48
  }

  @rows_total 1223

  test "every_row_is_run_or_held" do
    rows = Corpus.rows()

    assert Enum.sort(Corpus.files()) == Testdata.files(),
           "the catalogue enumerates #{inspect(Enum.sort(Corpus.files()))} but the corpus holds " <>
             "#{inspect(Testdata.files())}. Fix: add every vector file, and its rows, to " <>
             "Hoarddb.Conformance.Corpus."

    assert length(rows) == @rows_total,
           "the catalogue lists #{length(rows)} rows where the corpus has #{@rows_total}. " <>
             "Fix: enumerate every row of every file in Hoarddb.Conformance.Corpus."

    for {file, count} <- @rows_per_file do
      listed = Enum.count(rows, &(&1.file == file))

      assert listed == count,
             "the catalogue lists #{listed} rows of #{file} where the file has #{count}. " <>
               "Fix: enumerate every row of the file in Hoarddb.Conformance.Corpus."
    end

    keys = Enum.map(rows, & &1.key)
    duplicates = keys -- Enum.uniq(keys)

    assert duplicates == [],
           "these corpus row keys are listed more than once: #{inspect(Enum.uniq(duplicates))}. " <>
             "Fix: give each row of a file a name of its own."

    registry = Corpus.registry()
    missing = Held.uncovered(registry, keys)

    assert missing == [],
           "#{length(missing)} of #{length(keys)} corpus rows are neither run by a test nor held by " <>
             "a registered rule, starting with #{inspect(Enum.take(missing, 5))}. Fix: register the " <>
             "test that replays the row, or hold it with a rule that says why and what lifts the hold."

    for rule <- Held.rules(registry) do
      held = Held.held_count(registry, rule.name)

      assert held == rule.row_count,
             "the rule \"#{rule.name}\" counts #{rule.row_count} rows and holds #{held}. " <>
               "Fix: hold exactly the rows the rule's count names, or correct the count."
    end
  end
end
