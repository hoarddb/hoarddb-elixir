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

defmodule Hoarddb.Wire.Uvarint.Refusal do
  @moduledoc """
  Bytes that are not a canonical uvarint, and which of the four rules they broke.

  `refusal` names the rule, so a caller can tell a stream that ended mid-number
  from one that carries a number a length must never be; `message` names the fix.
  """

  defexception [:refusal, :message]

  @type refusal :: :cut_off | :not_shortest | :past_64_bits | :too_long

  @type t :: %__MODULE__{refusal: refusal(), message: String.t()}
end

defmodule Hoarddb.Wire.Uvarint do
  @moduledoc """
  The short variable-length integer the wire writes lengths of: seven bits a byte,
  low first, the high bit set while more bytes follow, and the number in its
  shortest form.

  A 64-bit number takes at most ten bytes, and its tenth byte carries only the top
  bit; anything wider, over-long, cut off or past `2^64 - 1` is refused with a
  `Hoarddb.Wire.Uvarint.Refusal` naming the rule and the fix, never a bare string.
  """

  import Bitwise

  alias Hoarddb.Wire.Uvarint.Refusal

  @max_width 10
  @limit 0x1_0000_0000_0000_0000

  @doc "The most bytes one 64-bit uvarint takes."
  @spec max_width() :: 10
  def max_width, do: @max_width

  @doc "The shortest encoding of `value`."
  @spec encode(non_neg_integer()) :: binary()
  def encode(value) when is_integer(value) and value >= 0 and value < @limit do
    encode_bytes(value, <<>>)
  end

  def encode(value) do
    raise ArgumentError,
          "A uvarint holds a 64-bit unsigned number, 0 to #{@limit - 1}, and " <>
            "#{inspect(value)} was given. Fix: pass the non-negative 64-bit integer the " <>
            "record writes."
  end

  @doc """
  Reads one number from the start of `bytes`, returning it with the width it took.
  Bytes after the number are left alone.
  """
  @spec read(binary()) :: {non_neg_integer(), pos_integer()}
  def read(bytes) when is_binary(bytes), do: read_byte(bytes, 0, 0)

  defp encode_bytes(value, bytes) when value < 0x80, do: <<bytes::binary, value>>

  defp encode_bytes(value, bytes) do
    encode_bytes(value >>> 7, <<bytes::binary, band(value, 0x7F) ||| 0x80>>)
  end

  defp read_byte(bytes, index, value) do
    if index >= byte_size(bytes) do
      refuse(
        :cut_off,
        "A uvarint is cut off after #{byte_size(bytes)} bytes, with the high bit still set. " <>
          "Fix: send every byte of the number; #{@max_width} bytes is the most a 64-bit " <>
          "uvarint takes."
      )
    end

    current = :binary.at(bytes, index)

    if index == @max_width - 1 do
      read_last_byte(current, value)
    else
      read_inner_byte(bytes, index, value, current)
    end
  end

  defp read_inner_byte(bytes, index, value, current) do
    value = bor(value, bsl(band(current, 0x7F), 7 * index))

    if band(current, 0x80) == 0 do
      if index > 0 and current == 0, do: refuse_not_shortest()
      {value, index + 1}
    else
      read_byte(bytes, index + 1, value)
    end
  end

  # The tenth byte carries bits 63 and up only, so 0 (an over-long form) and 1 (the
  # top bit) are the only bytes that can end a 64-bit number; anything else is past
  # 64 bits, and a set high bit means an eleventh byte would be needed.
  defp read_last_byte(current, value) do
    cond do
      band(current, 0x80) != 0 ->
        refuse(
          :too_long,
          "A uvarint is longer than #{@max_width} bytes, the most a 64-bit number takes. " <>
            "Fix: write the number in at most #{@max_width} bytes."
        )

      band(current, 0x7F) > 1 ->
        tenth_byte = Base.encode16(<<current>>, case: :lower)

        refuse(
          :past_64_bits,
          "A uvarint is past 64 bits: its tenth byte is 0x#{tenth_byte}. " <>
            "Fix: keep the number at 2^64-1 or below; the tenth byte holds only the top bit."
        )

      current == 0 ->
        refuse_not_shortest()

      true ->
        {bor(value, bsl(current, 63)), @max_width}
    end
  end

  defp refuse_not_shortest do
    refuse(
      :not_shortest,
      "A uvarint is not the shortest form of its number, and a length or index must be. " <>
        "Fix: drop the trailing zero byte; a number ends at the first byte without the high " <>
        "bit set."
    )
  end

  defp refuse(refusal, message), do: raise(Refusal, refusal: refusal, message: message)
end
