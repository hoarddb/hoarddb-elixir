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

defmodule Hoarddb.Ring.XxHash do
  @moduledoc """
  xxHash64 with seed 0, written here because neither OTP nor the standard
  library carries one.

  The driver needs it for one thing: the slot of a keyed document. A hash that
  is off by one byte sends a read to the wrong owner with no error, so the
  published reference values pin it before any slot is computed.
  """

  import Bitwise

  @mask 0xFFFFFFFFFFFFFFFF
  @prime1 0x9E3779B185EBCA87
  @prime2 0xC2B2AE3D27D4EB4F
  @prime3 0x165667B19E3779F9
  @prime4 0x85EBCA77C2B2AE63
  @prime5 0x27D4EB2F165667C5

  @doc """
  The xxHash64 of `input` with seed 0, as a 64-bit unsigned integer.
  """
  @spec hash64(binary()) :: non_neg_integer()
  def hash64(input) when is_binary(input) do
    length = byte_size(input)

    {hash, rest} =
      if length >= 32 do
        long(input)
      else
        {@prime5, input}
      end

    hash = band(hash + length, @mask)
    {rest, hash} = eights(rest, hash)
    {rest, hash} = fours(rest, hash)
    rest |> bytes(hash) |> avalanche()
  end

  # The four-lane path of an input of 32 bytes or more: each 32-byte stripe
  # folds one lane into each accumulator, and the accumulators are merged into
  # the hash when the input is spent.
  defp long(input) do
    start = {
      band(@prime1 + @prime2, @mask),
      @prime2,
      0,
      band(-@prime1, @mask)
    }

    {acc1, acc2, acc3, acc4, rest} = lanes(input, start)

    hash =
      band(rotl(acc1, 1) + rotl(acc2, 7) + rotl(acc3, 12) + rotl(acc4, 18), @mask)

    hash =
      hash
      |> merge(acc1)
      |> merge(acc2)
      |> merge(acc3)
      |> merge(acc4)

    {hash, rest}
  end

  defp lanes(
         <<lane1::little-unsigned-64, lane2::little-unsigned-64, lane3::little-unsigned-64,
           lane4::little-unsigned-64, rest::binary>>,
         {acc1, acc2, acc3, acc4}
       ) do
    lanes(
      rest,
      {round(acc1, lane1), round(acc2, lane2), round(acc3, lane3), round(acc4, lane4)}
    )
  end

  defp lanes(rest, {acc1, acc2, acc3, acc4}), do: {acc1, acc2, acc3, acc4, rest}

  defp eights(<<lane::little-unsigned-64, rest::binary>>, hash) do
    hash = band(bxor(hash, round(0, lane)), @mask)
    eights(rest, band(rotl(hash, 27) * @prime1 + @prime4, @mask))
  end

  defp eights(rest, hash), do: {rest, hash}

  defp fours(<<lane::little-unsigned-32, rest::binary>>, hash) do
    hash = band(bxor(hash, band(lane * @prime1, @mask)), @mask)
    {rest, band(rotl(hash, 23) * @prime2 + @prime3, @mask)}
  end

  defp fours(rest, hash), do: {rest, hash}

  defp bytes(<<byte, rest::binary>>, hash) do
    hash = band(bxor(hash, band(byte * @prime5, @mask)), @mask)
    bytes(rest, band(rotl(hash, 11) * @prime1, @mask))
  end

  defp bytes(<<>>, hash), do: hash

  defp avalanche(hash) do
    hash = band(bxor(hash, bsr(hash, 33)), @mask)
    hash = band(hash * @prime2, @mask)
    hash = band(bxor(hash, bsr(hash, 29)), @mask)
    hash = band(hash * @prime3, @mask)
    band(bxor(hash, bsr(hash, 32)), @mask)
  end

  defp round(accumulator, lane) do
    band(rotl(band(accumulator + lane * @prime2, @mask), 31) * @prime1, @mask)
  end

  defp merge(hash, accumulator) do
    band(band(bxor(hash, round(0, accumulator)), @mask) * @prime1 + @prime4, @mask)
  end

  defp rotl(bits, places) do
    band(bor(bsl(bits, places), bsr(bits, 64 - places)), @mask)
  end
end
