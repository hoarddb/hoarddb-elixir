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

defmodule Hoarddb.BsonDecodeTest do
  @moduledoc """
  The `decode`, `reject`, `encode_refuse` and `datetime_floor` rows of
  `bson-vectors/v1.json`, and the depth limit the reader holds.

  A decoded document is compared field by field, not byte for byte, because a
  document keeps the last value of a repeated key in the position of the first: the
  row's `last_wins_document`. The bytes are compared only where the corpus says they
  come back unchanged and the row has no repeated key to lose.

  Tagged `:bson_decode` and `:bson`, so `mix test --only bson` runs every BSON row.
  """

  use ExUnit.Case, async: true

  import Bitwise

  @moduletag :bson
  @moduletag :bson_decode

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.ProtocolError
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Conformance.BsonCorpus
  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex

  @corpus_file "bson-vectors/v1.json"

  @exponent_mask 0x7FF0000000000000
  @mantissa_mask 0x000FFFFFFFFFFFFF

  test "the reader rows are the ones this test was written for" do
    assert BsonCorpus.format() == "hoarddb-bson-vectors/1"

    assert length(BsonCorpus.decode_rows()) == 13,
           "the corpus holds #{length(BsonCorpus.decode_rows())} decode rows where this test " <>
             "was written for 13. Fix: replay the new rows rather than widening the number."

    assert length(BsonCorpus.reject_rows()) == 53,
           "the corpus holds #{length(BsonCorpus.reject_rows())} reject rows where this test " <>
             "was written for 53. Fix: replay the new rows rather than widening the number."

    assert length(BsonCorpus.encode_refuse_rows()) == 1,
           "the corpus holds #{length(BsonCorpus.encode_refuse_rows())} encode_refuse rows " <>
             "where this test was written for 1. Fix: replay the new row rather than widening " <>
             "the number."

    assert length(BsonCorpus.datetime_floor_rows()) == 11,
           "the corpus holds #{length(BsonCorpus.datetime_floor_rows())} datetime_floor rows " <>
             "where this test was written for 11. Fix: replay the new rows rather than widening " <>
             "the number."

    assert Reader.max_depth() == BsonCorpus.max_depth(),
           "the reader holds #{Reader.max_depth()} levels where the corpus's limit is " <>
             "#{BsonCorpus.max_depth()}. Fix: write down the same limit the corpus declares."

    assert Writer.max_depth() == BsonCorpus.max_depth(),
           "the writer holds #{Writer.max_depth()} levels where the corpus's limit is " <>
             "#{BsonCorpus.max_depth()}. Fix: write down the same limit the corpus declares."
  end

  test "every decode row reads its document" do
    Enum.each(BsonCorpus.decode_rows(), fn row ->
      read = Reader.read(Hex.to_bytes(row.hex))

      assert difference(row.document, read, row.name) == nil,
             "#{row.name}: #{difference(row.document, read, row.name)}"

      if row.reencodes_identically and not row.repeats_a_key do
        assert Hex.from_bytes(Writer.write(read)) == row.hex,
               "#{row.name}: the decoded document does not write its own bytes back"
      end
    end)
  end

  test "every reject row is refused as a protocol error" do
    Enum.each(BsonCorpus.reject_rows(), fn row ->
      assert row.refusal == "ProtocolError",
             "#{row.name}: the corpus names the refusal #{inspect(row.refusal)}, and this " <>
               "driver refuses bad bytes with Hoarddb.Bson.ProtocolError."

      refusal = read_or_fail(row)

      assert refusal.message =~ "Fix:",
             "#{row.name}: the refusal #{inspect(refusal.message)} does not name the fix. " <>
               "Fix: every refusal ends with the 'Fix:' sentence a caller can act on."
    end)
  end

  test "the encoder refuses the NUL key before it writes a byte" do
    Enum.each(BsonCorpus.encode_refuse_rows(), fn row ->
      assert row.refusal == "InvalidArgumentError",
             "#{row.name}: the corpus names the refusal #{inspect(row.refusal)}."

      refusal = assert_raise ArgumentError, fn -> Writer.write(row.document) end

      assert refusal.message =~ "NUL",
             "#{row.name}: the refusal #{inspect(refusal.message)} does not name the NUL key."
    end)
  end

  test "every datetime floor row floors to its millis and reads back" do
    Enum.each(BsonCorpus.datetime_floor_rows(), fn row ->
      millis = String.to_integer(row.expected_millis)

      from_millis = Document.new([{"t", Value.datetime(millis)}])
      from_instant = Document.new([{"t", Value.datetime(row.instant)}])

      assert Hex.from_bytes(Writer.write(from_instant)) == row.hex,
             "#{row.name}: the instant #{inspect(row.instant)} does not floor to the millis " <>
               "of #{row.hex}. Fix: floor toward negative infinity, never toward the epoch."

      assert Hex.from_bytes(Writer.write(from_millis)) == row.hex,
             "#{row.name}: the millis #{millis} do not write the row's bytes."

      read = Reader.read(Hex.to_bytes(row.hex))

      assert {:ok, %Value{type: :datetime, payload: ^millis}} = Document.fetch(read, "t"),
             "#{row.name}: the bytes read as #{inspect(Document.fetch(read, "t"))} instead of " <>
               "a datetime of #{millis} milliseconds."
    end)
  end

  test "a document at the depth limit reads back" do
    documents = nested_documents(Reader.max_depth())
    assert difference(documents, Reader.read(Writer.write(documents)), "documents") == nil

    arrays = nested_arrays(Reader.max_depth())
    assert difference(arrays, Reader.read(Writer.write(arrays)), "arrays") == nil
  end

  test "every row this test replays is registered as run" do
    kinds = BsonCorpus.vectors() |> Enum.frequencies_by(&Map.fetch!(&1, "kind"))

    assert Enum.sum(Map.values(kinds)) == 196,
           "the corpus holds #{Enum.sum(Map.values(kinds))} rows where this test was written " <>
             "for 196. Fix: add the new row to a test rather than changing the count."

    assert kinds["decode"] == 13 and kinds["reject"] == 53
    assert kinds["encode_refuse"] == 1 and kinds["datetime_floor"] == 11

    listed =
      Corpus.rows()
      |> Enum.filter(&(&1.file == @corpus_file))
      |> Enum.map(& &1.name)
      |> MapSet.new()

    replayed =
      Enum.map(BsonCorpus.decode_rows(), &{&1.name, "every decode row reads its document"}) ++
        Enum.map(
          BsonCorpus.reject_rows(),
          &{&1.name, "every reject row is refused as a protocol error"}
        ) ++
        Enum.map(
          BsonCorpus.encode_refuse_rows(),
          &{&1.name, "the encoder refuses the NUL key before it writes a byte"}
        ) ++
        Enum.map(
          BsonCorpus.datetime_floor_rows(),
          &{&1.name, "every datetime floor row floors to its millis and reads back"}
        )

    unlisted = Enum.reject(replayed, fn {name, _test} -> MapSet.member?(listed, name) end)

    assert unlisted == [],
           "the catalogue lists no bson row named #{inspect(Enum.take(unlisted, 5))}, so a " <>
             "replay of it would not count. Fix: enumerate every row of #{@corpus_file} in " <>
             "Hoarddb.Conformance.Corpus."

    keys = Enum.map(replayed, fn {name, _test} -> "#{@corpus_file}:#{name}" end)

    registry =
      Enum.reduce(replayed, Held.new(), fn {name, test}, registry ->
        Held.run(registry, "#{@corpus_file}:#{name}", test)
      end)

    assert Held.uncovered(registry, keys) == [],
           "these rows this test replays carry no run disposition: " <>
             inspect(Held.uncovered(registry, keys))

    assert length(replayed) == 78,
           "this test replays #{length(replayed)} rows where the corpus holds 13 decode, 53 " <>
             "reject, 1 encode_refuse and 11 datetime_floor rows. Fix: replay every row of " <>
             "all four kinds."
  end

  # The root document is depth 1, and every embedded document adds one. The writer
  # and the reader must agree on the limit, so a document at it is built the way a
  # caller would and read back unchanged.
  defp nested_documents(depth) do
    Enum.reduce(2..depth//1, Document.new([{"leaf", Value.int32(1)}]), fn _level, inner ->
      Document.new([{"document", Value.document(inner)}])
    end)
  end

  # The root is depth 1, its one field is the outermost array at depth 2, and every
  # array in it adds a level.
  defp nested_arrays(depth) do
    items =
      Enum.reduce(2..(depth - 1)//1, Value.int32(1), fn _level, inner ->
        Value.array([inner])
      end)

    Document.new([{"array", Value.array([items])}])
  end

  # A reject row must raise, and the row's own name is what makes a regression
  # readable. flunk/1 is not a ProtocolError, so it is never caught here.
  defp read_or_fail(row) do
    Reader.read(Hex.to_bytes(row.hex))
    flunk("#{row.name} (#{row.reason}) was accepted, and the corpus refuses it")
  rescue
    refusal in ProtocolError -> refusal
  end

  defp difference(%Document{} = expected, %Document{} = actual, where) do
    expected_entries = Document.to_list(expected)
    actual_entries = Document.to_list(actual)
    expected_keys = Enum.map(expected_entries, &elem(&1, 0))
    actual_keys = Enum.map(actual_entries, &elem(&1, 0))

    if expected_keys != actual_keys do
      "#{where}: the row holds the fields #{inspect(expected_keys)} and the document read " <>
        "here has #{inspect(actual_keys)}"
    else
      expected_entries
      |> Enum.zip(actual_entries)
      |> Enum.map(fn {{key, expected_value}, {_key, actual_value}} ->
        value_difference(expected_value, actual_value, "#{where}.#{key}")
      end)
      |> Enum.reject(&is_nil/1)
      |> List.first()
    end
  end

  defp difference(_expected, actual, where) do
    "#{where}: the row holds a document and the reader gave #{inspect(actual)}"
  end

  defp value_difference(
         %Value{type: type, payload: expected},
         %Value{type: type, payload: actual},
         where
       )
       when type == :double do
    if double_same?(expected, actual) do
      nil
    else
      "#{where}: the row holds the double bits 0x#{Integer.to_string(expected, 16)} and the " <>
        "document read here has 0x#{Integer.to_string(actual, 16)}"
    end
  end

  defp value_difference(
         %Value{type: :document, payload: expected},
         %Value{type: :document, payload: actual},
         where
       ),
       do: difference(expected, actual, where)

  defp value_difference(
         %Value{type: :array, payload: expected},
         %Value{type: :array, payload: actual},
         where
       ) do
    if length(expected) != length(actual) do
      "#{where}: the row holds #{length(expected)} items and the document read here has " <>
        "#{length(actual)}"
    else
      expected
      |> Enum.zip(actual)
      |> Enum.with_index()
      |> Enum.map(fn {{expected_value, actual_value}, index} ->
        value_difference(expected_value, actual_value, "#{where}[#{index}]")
      end)
      |> Enum.reject(&is_nil/1)
      |> List.first()
    end
  end

  defp value_difference(
         %Value{type: type, payload: expected},
         %Value{type: type, payload: actual},
         where
       ) do
    if expected == actual do
      nil
    else
      "#{where}: the row holds #{inspect(expected)} and the document read here has " <>
        inspect(actual)
    end
  end

  defp value_difference(
         %Value{type: expected_type},
         %Value{type: actual_type},
         where
       ),
       do:
         "#{where}: the row holds a #{expected_type} and the document read here has #{actual_type}"

  defp value_difference(_expected, actual, where),
    do: "#{where}: the row holds a BSON value and the reader gave #{inspect(actual)}"

  # Every NaN payload reads as NaN, so NaN is compared as NaN and every other double
  # by its bits, which keeps -0 apart from 0.
  defp double_same?(expected, actual) do
    if nan?(expected), do: nan?(actual), else: expected == actual
  end

  defp nan?(bits) do
    (bits &&& @exponent_mask) == @exponent_mask and (bits &&& @mantissa_mask) != 0
  end
end
