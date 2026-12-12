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

defmodule Hoarddb.Bson.Writer do
  @moduledoc """
  Writes a `Hoarddb.Bson.Document` to the bytes the wire carries.

  A BSON document puts its own length before its fields, so the writer builds the
  fields first and writes the length from the bytes they came to: a length is never
  guessed from a field count, where a multibyte key or a nested document would make
  it wrong. Every refusal names what could not be written and the fix, and happens
  before a byte leaves the writer.
  """

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value

  @max_depth 100
  @null_octet <<0>>

  @doc """
  The deepest nesting the writer accepts; the root document is depth 1, and every
  embedded document or array adds one.
  """
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc "The BSON bytes of the document."
  @spec write(Document.t()) :: binary()
  def write(%Document{} = document) do
    document |> write_document(1) |> IO.iodata_to_binary()
  end

  defp write_document(%Document{entries: entries}, depth) do
    check_depth(depth)
    fields = Enum.map(entries, fn {key, value} -> write_element(key, value, depth) end)
    length = 4 + IO.iodata_length(fields) + 1
    [<<length::little-signed-32>>, fields, 0]
  end

  # An array is a document whose keys are the element indices as text, so it carries
  # its own length and terminator in exactly the same way.
  defp write_array(items, depth) do
    check_depth(depth)

    fields =
      items
      |> Enum.with_index()
      |> Enum.map(fn {value, index} -> write_element(Integer.to_string(index), value, depth) end)

    length = 4 + IO.iodata_length(fields) + 1
    [<<length::little-signed-32>>, fields, 0]
  end

  defp write_element(key, %Value{type: type, payload: payload}, depth) do
    type_octet = type_octet(type, key)
    [type_octet, cstring(key, "The field name"), write_value(type, payload, key, depth)]
  end

  defp write_value(:double, bits, _key, _depth), do: <<bits::little-unsigned-64>>

  defp write_value(:string, text, key, _depth),
    do: bson_string(text, "The text of the field #{inspect(key)}")

  defp write_value(:document, %Document{} = document, _key, depth),
    do: write_document(document, depth + 1)

  defp write_value(:array, items, _key, depth), do: write_array(items, depth + 1)

  defp write_value(:binary, {sub_type, bytes}, _key, _depth) do
    # Subtype 0x02, the deprecated old binary, carries a second, inner length: the
    # payload's own byte count, which a reader drops and this writer puts back.
    old_binary = sub_type == 2
    length = byte_size(bytes) + if(old_binary, do: 4, else: 0)
    inner = if old_binary, do: <<byte_size(bytes)::little-signed-32>>, else: []
    [<<length::little-signed-32, sub_type>>, inner, bytes]
  end

  defp write_value(:undefined, _payload, _key, _depth), do: []
  defp write_value(:object_id, bytes, _key, _depth), do: bytes
  defp write_value(:boolean, true, _key, _depth), do: <<1>>
  defp write_value(:boolean, false, _key, _depth), do: <<0>>
  defp write_value(:datetime, milliseconds, _key, _depth), do: <<milliseconds::little-signed-64>>
  defp write_value(:null, _payload, _key, _depth), do: []

  defp write_value(:regex, {pattern, options}, key, _depth) do
    [
      cstring(pattern, "The pattern of the field #{inspect(key)}"),
      cstring(options, "The options of the field #{inspect(key)}")
    ]
  end

  defp write_value(:db_pointer, {namespace, object_id}, key, _depth),
    do: [bson_string(namespace, "The namespace of the field #{inspect(key)}"), object_id]

  defp write_value(:javascript, code, key, _depth),
    do: bson_string(code, "The code of the field #{inspect(key)}")

  defp write_value(:symbol, text, key, _depth),
    do: bson_string(text, "The symbol of the field #{inspect(key)}")

  defp write_value(:javascript_with_scope, {code, %Document{} = scope}, key, depth) do
    body = [
      bson_string(code, "The code of the field #{inspect(key)}"),
      write_document(scope, depth + 1)
    ]

    # The scoped code's length takes its own four bytes in, as a document's does.
    [<<4 + IO.iodata_length(body)::little-signed-32>>, body]
  end

  defp write_value(:int32, number, _key, _depth), do: <<number::little-signed-32>>

  # The wire order is the increment, then the seconds, the reverse of how a
  # timestamp reads.
  defp write_value(:timestamp, {seconds, increment}, _key, _depth),
    do: <<increment::little-unsigned-32, seconds::little-unsigned-32>>

  defp write_value(:int64, number, _key, _depth), do: <<number::little-signed-64>>

  defp write_value(:decimal128, {low, high}, _key, _depth),
    do: <<low::little-unsigned-64, high::little-unsigned-64>>

  defp write_value(:min_key, _payload, _key, _depth), do: []
  defp write_value(:max_key, _payload, _key, _depth), do: []

  defp type_octet(:double, _key), do: 0x01
  defp type_octet(:string, _key), do: 0x02
  defp type_octet(:document, _key), do: 0x03
  defp type_octet(:array, _key), do: 0x04
  defp type_octet(:binary, _key), do: 0x05
  defp type_octet(:undefined, _key), do: 0x06
  defp type_octet(:object_id, _key), do: 0x07
  defp type_octet(:boolean, _key), do: 0x08
  defp type_octet(:datetime, _key), do: 0x09
  defp type_octet(:null, _key), do: 0x0A
  defp type_octet(:regex, _key), do: 0x0B
  defp type_octet(:db_pointer, _key), do: 0x0C
  defp type_octet(:javascript, _key), do: 0x0D
  defp type_octet(:symbol, _key), do: 0x0E
  defp type_octet(:javascript_with_scope, _key), do: 0x0F
  defp type_octet(:int32, _key), do: 0x10
  defp type_octet(:timestamp, _key), do: 0x11
  defp type_octet(:int64, _key), do: 0x12
  defp type_octet(:decimal128, _key), do: 0x13
  defp type_octet(:min_key, _key), do: 0xFF
  defp type_octet(:max_key, _key), do: 0x7F

  defp type_octet(type, key) do
    raise ArgumentError,
          "The field #{inspect(key)} is type #{inspect(type)}, which has no BSON wire byte. " <>
            "Fix: build the value with one of the Hoarddb.Bson.Value functions rather than " <>
            "hand-building a value struct."
  end

  # A BSON string is a byte count, the bytes and a NUL. The count takes the NUL in,
  # hence the +1.
  defp bson_string(text, what) do
    text = encoded(text, what)
    [<<byte_size(text) + 1::little-signed-32>>, text, @null_octet]
  end

  # A cstring is the bytes and a NUL, with no count: the value ends at the first NUL,
  # so a NUL inside it would end it early and shift every later byte.
  defp cstring(text, what) do
    text = encoded(text, what)

    if String.contains?(text, @null_octet) do
      raise ArgumentError,
            "#{what} #{inspect(text)} holds a NUL character, and a BSON value written " <>
              "without a length ends at its first NUL. Fix: remove the NUL, or store that " <>
              "text as a Value.string/1, which carries its length."
    end

    [text, @null_octet]
  end

  defp encoded(text, what) when is_binary(text) do
    if String.valid?(text) do
      text
    else
      raise ArgumentError,
            "#{what} is not valid UTF-8, so it has no BSON bytes: a string built from a lone " <>
              "half of a surrogate pair is the usual cause. Fix: pass valid Unicode text."
    end
  end

  defp check_depth(depth) when depth > @max_depth do
    raise ArgumentError,
          "The document is #{depth} levels deep and BSON holds #{@max_depth}: the root document " <>
            "is depth 1 and every embedded document or array adds one. Fix: flatten the " <>
            "document, or store the nested part as a separate document."
  end

  defp check_depth(_depth), do: :ok
end
