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

defmodule Hoarddb.Conformance.BsonCorpus do
  @moduledoc false

  # The rows of `bson-vectors/v1.json` this driver replays, parsed once per call.
  # The typed JSON forms are the corpus's own `$` tags, described by the file's
  # `value_forms` member: a plain JSON object is never a document here.

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata

  @corpus_file "bson-vectors/v1.json"

  def file, do: @corpus_file

  def vectors, do: Map.fetch!(document(), "vectors")

  def format, do: Map.fetch!(document(), "format")

  def limits, do: Map.fetch!(document(), "limits")

  def default_document_limit_bytes, do: Map.fetch!(limits(), "default_document_limit_bytes")

  def frame_payload_max_bytes, do: Map.fetch!(limits(), "frame_payload_max_bytes")

  def max_depth, do: Map.fetch!(limits(), "max_depth")

  def encode_rows do
    for row <- vectors(), row["kind"] == "encode" do
      %{name: row["name"], document: document(row["document"]), hex: row["hex"]}
    end
  end

  @doc "The 13 `decode` rows: bytes the server accepts, and the document they read as."
  def decode_rows do
    for row <- vectors(), row["kind"] == "decode" do
      # A repeated key makes the row carry the mapping form it must read as; without
      # one the document is the same either way.
      repeats_a_key = Map.has_key?(row, "last_wins_document")

      %{
        name: row["name"],
        hex: row["hex"],
        document:
          document(if(repeats_a_key, do: row["last_wins_document"], else: row["document"])),
        reencodes_identically: row["reencodes_identically"],
        repeats_a_key: repeats_a_key
      }
    end
  end

  @doc "The 53 `reject` rows: bytes a reader must refuse."
  def reject_rows do
    for row <- vectors(), row["kind"] == "reject" do
      %{name: row["name"], hex: row["hex"], refusal: row["refusal"], reason: row["reason"]}
    end
  end

  @doc "The `encode_refuse` rows: documents a writer must refuse before writing a byte."
  def encode_refuse_rows do
    for row <- vectors(), row["kind"] == "encode_refuse" do
      %{name: row["name"], document: document(row["document"]), refusal: row["refusal"]}
    end
  end

  @doc "The 11 `datetime_floor` rows: an instant, the millis it floors to, and the bytes."
  def datetime_floor_rows do
    for row <- vectors(), row["kind"] == "datetime_floor" do
      %{
        name: row["name"],
        hex: row["hex"],
        instant: row["instant"],
        expected_millis: row["expected_millis"]
      }
    end
  end

  def size_rows do
    for row <- vectors(), row["kind"] == "size" do
      recipe = row["recipe"]

      %{
        name: row["name"],
        key: Map.fetch!(recipe, "key"),
        fill: Map.fetch!(recipe, "fill"),
        fill_bytes: Map.fetch!(recipe, "fill_bytes"),
        document_bytes: Map.fetch!(row, "document_bytes"),
        sha256: Map.fetch!(row, "sha256"),
        fits_one_frame: Map.fetch!(row, "fits_one_frame"),
        within_default_document_limit: Map.fetch!(row, "within_default_document_limit")
      }
    end
  end

  @doc "The document the typed JSON `{\"$doc\": [[key, value], ...]}` describes."
  def document(%{"$doc" => pairs}) do
    Document.new(Enum.map(pairs, fn [key, value] -> {key, value(value)} end))
  end

  def document(other) do
    raise ArgumentError,
          "A corpus document is written as {\"$doc\": [[key, value], ...]} and this one is " <>
            "#{inspect(other)}. Fix: write every document in the $doc form."
  end

  defp value(:null), do: Value.null()
  defp value(true), do: Value.boolean(true)
  defp value(false), do: Value.boolean(false)
  defp value(text) when is_binary(text), do: Value.string(text)
  defp value(items) when is_list(items), do: Value.array(Enum.map(items, &value/1))
  defp value(%{"$doc" => _pairs} = document), do: Value.document(document(document))

  defp value(%{"$numberInt" => text}), do: Value.int32(String.to_integer(text))
  defp value(%{"$numberLong" => text}), do: Value.int64(String.to_integer(text))
  defp value(%{"$numberDouble" => text}), do: Value.double_bits(double_bits(text))

  defp value(%{"$numberDecimal" => text}), do: Value.decimal128(text)

  defp value(%{"$date" => %{"$numberLong" => text}}),
    do: Value.datetime(String.to_integer(text))

  defp value(%{"$binary" => %{"hex" => hex, "subType" => sub_type}}),
    do: Value.binary(String.to_integer(sub_type, 16), Hex.to_bytes(hex))

  defp value(%{"$oid" => hex}), do: Value.object_id(Hex.to_bytes(hex))

  defp value(%{"$timestamp" => %{"t" => seconds, "i" => increment}}),
    do: Value.timestamp(seconds, increment)

  defp value(%{"$regularExpression" => %{"pattern" => pattern, "options" => options}}),
    do: Value.regex(pattern, options)

  defp value(%{"$code" => code}), do: Value.javascript(code)

  defp value(%{"$codeWithScope" => %{"code" => code, "scope" => scope}}),
    do: Value.javascript_with_scope(code, document(scope))

  defp value(%{"$symbol" => text}), do: Value.symbol(text)
  defp value(%{"$undefined" => _}), do: Value.undefined()
  defp value(%{"$minKey" => _}), do: Value.min_key()
  defp value(%{"$maxKey" => _}), do: Value.max_key()

  defp value(%{"$dbPointer" => %{"namespace" => namespace, "oid" => oid}}),
    do: Value.db_pointer(namespace, Hex.to_bytes(oid))

  defp value(other) do
    raise ArgumentError,
          "The typed JSON value #{inspect(other)} is not one the corpus knows. Fix: use one of " <>
            "the $ tags listed under value_forms in #{@corpus_file}."
  end

  # The three values a parser must not guess, plus the ones it may: the corpus's "NaN"
  # is the quiet NaN 0x7ff8000000000000, and "-0" is a different value from zero.
  defp double_bits("NaN"), do: 0x7FF8000000000000
  defp double_bits("Infinity"), do: 0x7FF0000000000000
  defp double_bits("-Infinity"), do: 0xFFF0000000000000
  defp double_bits("-0"), do: 0x8000000000000000

  defp double_bits(text) do
    {number, rest} = Float.parse(text)

    if rest != "" do
      raise ArgumentError,
            "The corpus double #{inspect(text)} did not parse to the end: #{inspect(rest)} is " <>
              "left over. Fix: check the row under value_forms in #{@corpus_file}."
    end

    <<bits::unsigned-64>> = <<number::float-64>>
    bits
  end

  defp document, do: Testdata.load(@corpus_file)
end
