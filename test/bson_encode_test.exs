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

defmodule Hoarddb.BsonEncodeTest do
  @moduledoc """
  The `encode` and `size` rows of `bson-vectors/v1.json`: a typed document in, the
  exact bytes the server's encoder writes out. The same corpus loader parses the
  `decode`, `reject`, `encode_refuse` and `datetime_floor` rows, which
  `Hoarddb.BsonDecodeTest` replays.

  Tagged `:bson_encode` and `:bson`, so `mix test --only bson` runs every BSON row.
  """

  use ExUnit.Case, async: true

  @moduletag :bson
  @moduletag :bson_encode

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Conformance.BsonCorpus
  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex

  @corpus_file "bson-vectors/v1.json"

  test "the corpus is the one this test was written for" do
    assert BsonCorpus.format() == "hoarddb-bson-vectors/1"

    assert length(BsonCorpus.encode_rows()) == 112,
           "the corpus holds #{length(BsonCorpus.encode_rows())} encode rows where this test " <>
             "was written for 112. Fix: replay the new rows rather than widening the number."

    assert length(BsonCorpus.size_rows()) == 6,
           "the corpus holds #{length(BsonCorpus.size_rows())} size rows where this test was " <>
             "written for 6. Fix: replay the new rows rather than widening the number."

    assert BsonCorpus.default_document_limit_bytes() == 25_165_824
    assert BsonCorpus.frame_payload_max_bytes() == 33_554_415

    assert Writer.max_depth() == BsonCorpus.max_depth(),
           "the writer holds #{Writer.max_depth()} levels where the corpus's limit is " <>
             "#{BsonCorpus.max_depth()}. Fix: write down the same limit the corpus declares."
  end

  test "every encode row writes exactly its bytes" do
    rows = BsonCorpus.encode_rows()

    failures =
      Enum.flat_map(rows, fn row ->
        case written(row.document, row.hex) do
          :ok -> []
          description -> ["#{row.name}: #{description}"]
        end
      end)

    assert failures == [],
           "#{length(failures)} of #{length(rows)} encode rows did not write their bytes:\n" <>
             Enum.map_join(Enum.take(failures, 5), "\n", & &1)
  end

  test "every size row writes a document of its length" do
    rows = BsonCorpus.size_rows()

    failures =
      Enum.flat_map(rows, fn row ->
        assert byte_size(row.fill) == 1,
               "#{row.name}: the fill #{inspect(row.fill)} is not one byte, so fill_bytes " <>
                 "would not be a byte count. Fix: check the recipe under bson-vectors/v1.json."

        document =
          Document.new([{row.key, Value.string(String.duplicate(row.fill, row.fill_bytes))}])

        written = Writer.write(document)

        problems =
          [
            if(byte_size(written) == row.document_bytes,
              do: nil,
              else:
                "#{row.name}: the writer wrote #{byte_size(written)} bytes where the corpus " <>
                  "names #{row.document_bytes}"
            ),
            if(Base.encode16(:crypto.hash(:sha256, written), case: :lower) == row.sha256,
              do: nil,
              else:
                "#{row.name}: the writer's bytes hash to a different SHA-256 than the corpus names"
            ),
            if(
              byte_size(written) <= BsonCorpus.default_document_limit_bytes() ==
                row.within_default_document_limit,
              do: nil,
              else:
                "#{row.name}: the corpus says within_default_document_limit is " <>
                  "#{row.within_default_document_limit}, and #{byte_size(written)} bytes against " <>
                  "the limit #{BsonCorpus.default_document_limit_bytes()} says otherwise"
            ),
            if(byte_size(written) <= BsonCorpus.frame_payload_max_bytes() == row.fits_one_frame,
              do: nil,
              else:
                "#{row.name}: the corpus says fits_one_frame is #{row.fits_one_frame}, and " <>
                  "#{byte_size(written)} bytes against the frame payload maximum " <>
                  "#{BsonCorpus.frame_payload_max_bytes()} says otherwise"
            )
          ]
          |> Enum.reject(&is_nil/1)

        problems
      end)

    assert failures == [],
           "#{length(failures)} checks of the #{length(rows)} size rows failed:\n" <>
             Enum.map_join(failures, "\n", & &1)
  end

  test "every row this test replays is registered as run" do
    kinds = BsonCorpus.vectors() |> Enum.frequencies_by(&Map.fetch!(&1, "kind"))

    assert Enum.sort(Map.keys(kinds)) ==
             ["datetime_floor", "decode", "encode", "encode_refuse", "reject", "size"],
           "the corpus holds the row kinds #{inspect(Enum.sort(Map.keys(kinds)))} where this " <>
             "driver knows encode, size, decode, reject, encode_refuse and datetime_floor. " <>
             "Fix: decide, for the new kind, which test runs its rows."

    assert Enum.sum(Map.values(kinds)) == 196,
           "the corpus holds #{Enum.sum(Map.values(kinds))} rows where this test was written for " <>
             "196. Fix: add the new row to a test rather than changing the count."

    assert kinds["encode"] == 112 and kinds["size"] == 6

    listed =
      Corpus.rows()
      |> Enum.filter(&(&1.file == @corpus_file))
      |> Enum.map(& &1.name)
      |> MapSet.new()

    replayed =
      Enum.map(BsonCorpus.encode_rows(), &{&1.name, "every encode row writes exactly its bytes"}) ++
        Enum.map(
          BsonCorpus.size_rows(),
          &{&1.name, "every size row writes a document of its length"}
        )

    unlisted = Enum.reject(replayed, fn {name, _test} -> MapSet.member?(listed, name) end)

    assert unlisted == [],
           "the catalogue lists no bson row named #{inspect(Enum.take(unlisted, 5))}, so a replay " <>
             "of it would not count. Fix: enumerate every row of #{@corpus_file} in " <>
             "Hoarddb.Conformance.Corpus."

    keys = Enum.map(replayed, fn {name, _test} -> "#{@corpus_file}:#{name}" end)

    registry =
      Enum.reduce(replayed, Held.new(), fn {name, test}, registry ->
        Held.run(registry, "#{@corpus_file}:#{name}", test)
      end)

    assert Held.uncovered(registry, keys) == [],
           "these rows this test replays carry no run disposition: " <>
             inspect(Held.uncovered(registry, keys))

    assert length(replayed) == 118,
           "this test replays #{length(replayed)} rows where the corpus holds 112 encode and 6 " <>
             "size rows. Fix: replay every row of both kinds."
  end

  defp written(document, expected_hex) do
    written = Writer.write(document)
    expected = Hex.to_bytes(expected_hex)

    if written == expected do
      :ok
    else
      offset = first_difference(written, expected, 0)

      "wrote #{byte_size(written)} bytes where the corpus has #{byte_size(expected)}; they " <>
        "first differ at byte #{offset}: wrote #{inspect(part(written, offset))}, expected " <>
        "#{inspect(part(expected, offset))}"
    end
  end

  defp first_difference(<<left_byte, left::binary>>, <<right_byte, right::binary>>, offset)
       when left_byte == right_byte,
       do: first_difference(left, right, offset + 1)

  defp first_difference(_left, _right, offset), do: offset

  defp part(binary, offset) when offset < byte_size(binary),
    do: binary_part(binary, offset, min(8, byte_size(binary) - offset))

  defp part(_binary, _offset), do: ""
end
