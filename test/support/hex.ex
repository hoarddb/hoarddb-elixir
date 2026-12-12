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

defmodule Hoarddb.Conformance.Hex do
  @moduledoc """
  Hex text to bytes and back, as the vector files write a payload.
  """

  @doc """
  Decodes `hex`, which must hold an even number of hex digits, into bytes.
  """
  @spec to_bytes(String.t()) :: binary()
  def to_bytes(hex) when is_binary(hex) do
    if rem(byte_size(hex), 2) == 1 do
      raise ArgumentError,
            "Hex string #{inspect(hex)} has #{byte_size(hex)} digits, an odd number. " <>
              "Fix: pass an even number of hex digits, such as #{inspect("0" <> hex)}."
    end

    decode(hex, 0, <<>>)
  end

  @doc "The lowercase hex text of `bytes`, the form every vector file uses."
  @spec from_bytes(binary()) :: String.t()
  def from_bytes(bytes) when is_binary(bytes), do: Base.encode16(bytes, case: :lower)

  defp decode(<<>>, _position, bytes), do: bytes

  defp decode(<<high, low, rest::binary>>, position, bytes) do
    decode(
      rest,
      position + 2,
      <<bytes::binary, nibble(high, position)::4, nibble(low, position + 1)::4>>
    )
  end

  defp nibble(digit, _position) when digit in ?0..?9, do: digit - ?0
  defp nibble(digit, _position) when digit in ?a..?f, do: digit - ?a + 10
  defp nibble(digit, _position) when digit in ?A..?F, do: digit - ?A + 10

  defp nibble(digit, position) do
    raise ArgumentError,
          "Hex string has #{inspect(<<digit>>)} at position #{position}, which is not a hex " <>
            "digit. Fix: use only 0-9, a-f and A-F."
  end
end
