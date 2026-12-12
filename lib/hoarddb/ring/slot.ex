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

defmodule Hoarddb.Ring.Slot do
  @moduledoc """
  The ring slot of a keyed document: the top 13 bits of the xxHash64 of its
  placement key, in a table of 8192 slots.

  A wrong slot reads and writes the wrong owner with no error, so the
  placement key is the server's own: the database name and the bucket name,
  each behind a uvarint length, then the encoded id.
  """

  import Bitwise

  alias Hoarddb.Ring.XxHash

  @count 8192
  @shift 51

  @doc "The slots of a ring table."
  @spec count() :: 8192
  def count, do: @count

  @doc """
  The slot of a keyed document, from its database, bucket and encoded id.
  """
  @spec of(String.t(), String.t(), binary()) :: non_neg_integer()
  def of(database, bucket, encoded_id)
      when is_binary(database) and is_binary(bucket) and is_binary(encoded_id) do
    database
    |> placement_key(bucket, encoded_id)
    |> XxHash.hash64()
    |> bsr(@shift)
  end

  @doc """
  The placement key: the database name and the bucket name, each behind a
  uvarint length, then the encoded id, so `("a", "bc")` and `("ab", "c")`
  hash apart.
  """
  @spec placement_key(String.t(), String.t(), binary()) :: binary()
  def placement_key(database, bucket, encoded_id)
      when is_binary(database) and is_binary(bucket) and is_binary(encoded_id) do
    IO.iodata_to_binary([
      uvarint(byte_size(database)),
      database,
      uvarint(byte_size(bucket)),
      bucket,
      encoded_id
    ])
  end

  defp uvarint(number) when number < 0x80, do: [number]

  defp uvarint(number), do: [bor(number, 0x80) | uvarint(bsr(number, 7))]
end
