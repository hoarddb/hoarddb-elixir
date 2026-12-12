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

defmodule Hoarddb.Bson.ProtocolError do
  @moduledoc """
  Refuses bytes that are not one complete BSON document.

  The bytes came off the wire, so the message names what is wrong with them and
  where; a caller can only report that back or discard the frame, and either needs
  the position.
  """

  defexception [:message]
end

defmodule Hoarddb.Bson.Reader do
  @moduledoc """
  Reads one complete BSON document from the bytes the wire carries.

  Every length the bytes carry is checked against the bytes that are there before
  it is used, so a declared length can never make the reader read past its input:
  the `reject` rows of `bson-vectors/v1.json` are exactly those checks. Text is
  decoded as strict UTF-8, never replaced, and a document nested deeper than
  `max_depth/0` is refused rather than recursed into.
  """

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.ProtocolError
  alias Hoarddb.Bson.Value

  @max_depth 100
  @null <<0>>

  @doc """
  The deepest nesting the reader accepts; the root document is depth 1, and every
  embedded document or array adds one.
  """
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc "The document the bytes hold, and nothing after it."
  @spec read(binary()) :: Document.t()
  def read(bytes) when is_binary(bytes) do
    if byte_size(bytes) == 0 do
      refuse(
        "The bytes are empty, and a BSON document is at least 5 bytes: a 4-byte length, " <>
          "the fields and a final 0x00. Fix: read the document's length from the front of " <>
          "the payload before reading the document."
      )
    end

    {document, position} = read_document(bytes, 0, byte_size(bytes), 1)

    if position != byte_size(bytes) do
      refuse(
        "The document ends at byte #{position} and #{byte_size(bytes) - position} byte(s) " <>
          "follow it. Fix: one document is one payload; take the document's 4-byte length " <>
          "and send nothing after it."
      )
    end

    document
  end

  defp read_document(bytes, position, limit, depth) do
    container_end = read_container_length(bytes, position, limit, depth, "document")
    {entries, position} = read_entries(bytes, position + 4, container_end, depth)

    # A repeated key keeps the position of its first insertion and the value of its
    # last, which is what a mapping decoder returns (decode/duplicate-keys).
    document =
      Enum.reduce(entries, Document.new(), fn {key, value}, document ->
        Document.put(document, key, value)
      end)

    {document, position}
  end

  # An array's keys are ignored on read: the elements come back in wire order
  # whatever the keys say (decode/array-keys-*).
  defp read_array(bytes, position, limit, depth) do
    container_end = read_container_length(bytes, position, limit, depth, "array")
    {entries, position} = read_entries(bytes, position + 4, container_end, depth)
    {Value.array(Enum.map(entries, fn {_key, value} -> value end)), position}
  end

  # The 4-byte length every document and array starts with, checked against the
  # bytes that are there and against the enclosing container before it is returned.
  defp read_container_length(bytes, position, limit, depth, what) do
    check_depth!(depth, position, what)

    {length, _position} =
      read_int32(bytes, position, limit, "the #{what} length at byte #{position}")

    cond do
      length < 0 ->
        refuse(
          "The #{what} at byte #{position} declares #{length} bytes, and a length is a " <>
            "signed 32-bit count that cannot be negative. Fix: write the number of bytes " <>
            "the container's own 4 length bytes, its fields and its final 0x00 add up to."
        )

      length < 5 ->
        refuse(
          "The #{what} at byte #{position} declares #{length} bytes, and a container is at " <>
            "least 5: its 4-byte length, one 0x00 terminator, and nothing else. Fix: write " <>
            "the number of bytes the container's own 4 length bytes, its fields and its " <>
            "final 0x00 add up to."
        )

      length > limit - position ->
        refuse(
          "The #{what} at byte #{position} declares #{length} bytes and only " <>
            "#{limit - position} are inside it. Fix: a length counts the bytes that are " <>
            "actually there; check the frame's payload length against the document's."
        )

      true ->
        position + length
    end
  end

  defp read_entries(bytes, position, container_end, depth),
    do: read_entries(bytes, position, container_end, depth, [])

  defp read_entries(bytes, position, container_end, depth, entries) do
    if position < container_end - 1 do
      marker = :binary.at(bytes, position)

      if marker == 0 do
        refuse(
          "A 0x00 type byte at byte #{position} ends the container early, and its length " <>
            "says it ends at byte #{container_end - 1}. Fix: a container's length counts " <>
            "every field plus the final 0x00; write the length the fields add up to."
        )
      end

      {key, position} =
        read_cstring(bytes, position + 1, container_end, "The field name at byte #{position + 1}")

      {value, position} = read_value(bytes, marker, position, container_end, depth)
      read_entries(bytes, position, container_end, depth, [{key, value} | entries])
    else
      require_terminator(bytes, position, container_end)
      {Enum.reverse(entries), container_end}
    end
  end

  defp require_terminator(bytes, position, container_end) do
    if position != container_end - 1 do
      refuse(
        "The fields run to byte #{position} and the container's length ends it at byte " <>
          "#{container_end - 1}. Fix: a container's length counts its own 4 length bytes, " <>
          "every field and the final 0x00."
      )
    end

    case :binary.at(bytes, position) do
      0 ->
        :ok

      byte ->
        refuse(
          "The last byte of the container, at byte #{position}, is 0x#{hex_byte(byte)} and " <>
            "not the 0x00 that ends a document. Fix: end every document and array with a " <>
            "0x00 terminator and count it in the container's length."
        )
    end
  end

  defp read_value(bytes, 0x01, position, limit, _depth) do
    {bits, position} = read_uint64(bytes, position, limit, "a double")
    {Value.double_bits(bits), position}
  end

  defp read_value(bytes, 0x02, position, limit, _depth) do
    {text, position} = read_string(bytes, position, limit, "The string at byte #{position}")
    {Value.string(text), position}
  end

  defp read_value(bytes, 0x03, position, limit, depth) do
    {document, position} = read_document(bytes, position, limit, depth + 1)
    {Value.document(document), position}
  end

  defp read_value(bytes, 0x04, position, limit, depth),
    do: read_array(bytes, position, limit, depth + 1)

  defp read_value(bytes, 0x05, position, limit, _depth) do
    start = position
    {length, position} = read_int32(bytes, position, limit, "the binary length at byte #{start}")

    if length < 0 or length > limit - position - 1 do
      refuse(
        "The binary at byte #{start} declares #{length} byte(s) of data and " <>
          if(length < 0,
            do:
              "a length is a signed 32-bit count that cannot be negative. Fix: write the " <>
                "byte count of the data, not of the subtype.",
            else:
              "only #{limit - position - 1} remain after its subtype byte. Fix: the length " <>
                "is the data's byte count and the subtype byte follows it."
          )
      )
    end

    sub_type = :binary.at(bytes, position)
    {data_start, data_length} = binary_data(bytes, sub_type, length, position, limit, start)
    payload = binary_part(bytes, data_start, data_length)
    {Value.binary(sub_type, payload), data_start + data_length}
  end

  defp read_value(_bytes, 0x06, position, _limit, _depth), do: {Value.undefined(), position}

  defp read_value(bytes, 0x07, position, limit, _depth) do
    object_id = take(bytes, position, 12, limit, "an ObjectId")
    {Value.object_id(object_id), position + 12}
  end

  defp read_value(bytes, 0x08, position, limit, _depth) do
    <<value>> = take(bytes, position, 1, limit, "a boolean")

    if value > 1 do
      refuse(
        "The boolean at byte #{position} is 0x#{hex_byte(value)} and a boolean is 0x00 or " <>
          "0x01. Fix: write the two values a boolean has, not the integer it looks like."
      )
    end

    {Value.boolean(value == 1), position + 1}
  end

  defp read_value(bytes, 0x09, position, limit, _depth) do
    {milliseconds, position} = read_int64(bytes, position, limit, "a datetime")
    {Value.datetime(milliseconds), position}
  end

  defp read_value(_bytes, 0x0A, position, _limit, _depth), do: {Value.null(), position}

  defp read_value(bytes, 0x0B, position, limit, _depth) do
    {pattern, position} =
      read_cstring(bytes, position, limit, "The regular-expression pattern at byte #{position}")

    {options, position} =
      read_cstring(bytes, position, limit, "The regular-expression options at byte #{position}")

    {Value.regex(pattern, options), position}
  end

  defp read_value(bytes, 0x0C, position, limit, _depth) do
    {namespace, position} =
      read_string(bytes, position, limit, "The DBPointer namespace at byte #{position}")

    object_id = take(bytes, position, 12, limit, "a DBPointer ObjectId")
    {Value.db_pointer(namespace, object_id), position + 12}
  end

  defp read_value(bytes, 0x0D, position, limit, _depth) do
    {code, position} = read_string(bytes, position, limit, "The code at byte #{position}")
    {Value.javascript(code), position}
  end

  defp read_value(bytes, 0x0E, position, limit, _depth) do
    {text, position} = read_string(bytes, position, limit, "The symbol at byte #{position}")
    {Value.symbol(text), position}
  end

  defp read_value(bytes, 0x0F, position, limit, depth) do
    start = position

    {total, position} =
      read_int32(bytes, position, limit, "the code-with-scope length at byte #{start}")

    cond do
      total < 4 ->
        refuse(
          "The code with scope at byte #{start} declares #{total} bytes and its length " <>
            "covers its own 4-byte length, so it is at least 4. Fix: write the number of " <>
            "bytes the element's length, code and scope add up to."
        )

      total > limit - start ->
        refuse(
          "The code with scope at byte #{start} declares #{total} bytes and only " <>
            "#{limit - start} are inside the document. Fix: write the number of bytes the " <>
            "element's length, code and scope add up to."
        )

      true ->
        :ok
    end

    end_position = start + total
    {code, position} = read_string(bytes, position, end_position, "The code at byte #{position}")
    {scope, position} = read_document(bytes, position, end_position, depth + 1)

    if position != end_position do
      refuse(
        "The code with scope at byte #{start} declares #{total} bytes and its code and " <>
          "scope end at byte #{position}. Fix: its length counts its own 4 bytes, the code " <>
          "string and the scope document, and nothing else."
      )
    end

    {Value.javascript_with_scope(code, scope), position}
  end

  defp read_value(bytes, 0x10, position, limit, _depth) do
    {number, position} = read_int32(bytes, position, limit, "an int32")
    {Value.int32(number), position}
  end

  defp read_value(bytes, 0x11, position, limit, _depth) do
    # The wire order is the increment, then the seconds, the reverse of how a
    # timestamp reads.
    {increment, position} = read_uint32(bytes, position, limit, "a timestamp")
    {seconds, position} = read_uint32(bytes, position, limit, "a timestamp")
    {Value.timestamp(seconds, increment), position}
  end

  defp read_value(bytes, 0x12, position, limit, _depth) do
    {number, position} = read_int64(bytes, position, limit, "an int64")
    {Value.int64(number), position}
  end

  defp read_value(bytes, 0x13, position, limit, _depth) do
    {low, position} = read_uint64(bytes, position, limit, "a decimal128")
    {high, position} = read_uint64(bytes, position, limit, "a decimal128")
    {Value.decimal128_bits(low, high), position}
  end

  defp read_value(_bytes, 0x7F, position, _limit, _depth), do: {Value.max_key(), position}
  defp read_value(_bytes, 0xFF, position, _limit, _depth), do: {Value.min_key(), position}

  defp read_value(_bytes, marker, position, _limit, _depth) do
    refuse(
      "The type byte 0x#{hex_byte(marker)} at byte #{position - 1} is not a BSON type. " <>
        "Fix: BSON type bytes are 0x01 to 0x13, 0x7F (max key) and 0xFF (min key)."
    )
  end

  # Subtype 0x02, the deprecated old binary, carries a second, inner length: the
  # data's own byte count, which a reader drops and the writer puts back.
  defp binary_data(_bytes, sub_type, length, position, _limit, _start) when sub_type != 2,
    do: {position + 1, length}

  defp binary_data(bytes, 2, length, position, limit, start) do
    if length < 4 do
      refuse(
        "The binary at byte #{start} is subtype 0x02 and holds #{length} byte(s) of data, " <>
          "and that subtype puts a 4-byte inner length before the data. Fix: write the " <>
          "inner length, which counts the data alone."
      )
    end

    {inner, _position} =
      read_int32(bytes, position + 1, limit, "the inner length at byte #{position + 1}")

    if inner != length - 4 do
      refuse(
        "The binary at byte #{start} is subtype 0x02 with an inner length of #{inner} and " <>
          "#{length - 4} byte(s) of data. Fix: the inner length counts the data alone."
      )
    end

    {position + 5, length - 4}
  end

  # A length-prefixed string: a byte count that takes in the NUL, the bytes and the NUL.
  defp read_string(bytes, position, limit, what) do
    {length, position} = read_int32(bytes, position, limit, "a string length at byte #{position}")

    cond do
      length < 1 ->
        refuse(
          "#{what} declares #{length} bytes and a string ends with a 0x00 that its length " <>
            "counts, so it is at least 1. Fix: a string's length is its byte count plus one."
        )

      length > limit - position ->
        refuse(
          "#{what} declares #{length} bytes and only #{limit - position} are inside the " <>
            "document. Fix: a string's length is its byte count plus one, and it must fit " <>
            "in the document."
        )

      true ->
        :ok
    end

    last = position + length - 1

    if :binary.at(bytes, last) != 0 do
      refuse(
        "#{what} at byte #{position} declares #{length} bytes and the last of them, at " <>
          "byte #{last}, is not the 0x00 that ends a string. Fix: a string's length " <>
          "includes the 0x00 that follows its bytes."
      )
    end

    text = binary_part(bytes, position, length - 1)
    check_utf8!(text, what)
    {text, position + length}
  end

  # A cstring: bytes and a NUL, with no length, so the value ends at the first NUL.
  defp read_cstring(bytes, position, limit, what) do
    case :binary.match(bytes, @null, scope: {position, limit - position}) do
      {index, 1} ->
        text = binary_part(bytes, position, index - position)
        check_utf8!(text, what)
        {text, index + 1}

      :nomatch ->
        refuse(
          "#{what} has no 0x00 before the container ends at byte #{limit}. Fix: a field " <>
            "name, a regular-expression part and an array key end with a 0x00 and carry no " <>
            "length of their own."
        )
    end
  end

  defp read_int32(bytes, position, limit, what) do
    <<number::little-signed-32>> = take(bytes, position, 4, limit, what)
    {number, position + 4}
  end

  defp read_int64(bytes, position, limit, what) do
    <<number::little-signed-64>> = take(bytes, position, 8, limit, what)
    {number, position + 8}
  end

  defp read_uint32(bytes, position, limit, what) do
    <<number::little-unsigned-32>> = take(bytes, position, 4, limit, what)
    {number, position + 4}
  end

  defp read_uint64(bytes, position, limit, what) do
    <<number::little-unsigned-64>> = take(bytes, position, 8, limit, what)
    {number, position + 8}
  end

  defp take(bytes, position, count, limit, what) do
    if limit - position < count do
      refuse(
        "Reading #{what} at byte #{position} needs #{count} byte(s) and the container ends " <>
          "at byte #{limit}. Fix: a value's width is fixed by its type byte, so the whole " <>
          "value has to be in the document."
      )
    end

    binary_part(bytes, position, count)
  end

  defp check_depth!(depth, position, what) when depth > @max_depth do
    refuse(
      "The #{what} at byte #{position} sits #{depth} levels deep and a decoder reads " <>
        "#{@max_depth}: the root document is depth 1 and every embedded document or array " <>
        "adds one. Fix: flatten the document to the limit before sending it; a deeper one " <>
        "is refused rather than read."
    )
  end

  defp check_depth!(_depth, _position, _what), do: :ok

  # Invalid UTF-8 is refused, not replaced: text the server did not send must not be
  # invented here, and a key that decoded to U+FFFD would become another field name.
  defp check_utf8!(text, what) do
    if String.valid?(text) do
      :ok
    else
      refuse(
        "#{what} is not valid UTF-8. Fix: BSON text is UTF-8 with no overlong form, no " <>
          "surrogate and no code point above U+10FFFF."
      )
    end
  end

  defp hex_byte(byte), do: byte |> Integer.to_string(16) |> String.pad_leading(2, "0")

  defp refuse(message), do: raise(ProtocolError, message: message)
end
