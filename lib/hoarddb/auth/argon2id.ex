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

defmodule Hoarddb.Auth.Argon2id do
  @moduledoc """
  The one place the driver calls an Argon2id implementation.

  `argon2_elixir` 5.0.0 (Apache-2.0, pinned exactly in `mix.exs`) is a NIF over
  the reference Argon2 C code. When it goes unmaintained, or OTP gains Argon2, only
  this file changes: `derive/6` is the driver's whole Argon2id surface, and the RFC
  known answers plus every row of `driver-vectors/scram-argon2id.json` police it.

  Two of the library's habits are not the wire's, and are corrected here: its
  `m_cost` is the base-2 exponent of the memory in KiB (`m_cost = 1U << m` in
  `c_src/argon2_nif.c`), not the KiB the credential carries, and `format: :raw_hash`
  is the tag in lowercase hex, not raw bytes.
  """

  # Argon2.NIF's own numbering: 0 is Argon2d, 1 is Argon2i, 2 is Argon2id.
  @argon2id 2

  @doc """
  Derives `length` bytes of Argon2id (version 0x13) output for `password` and
  `salt` at the work factors of one credential: `iterations` passes, `memory_kib`
  kibibytes of memory and `parallelism` lanes.

  The work factors always come from the credential in hand, never from a default
  here, so a node that changes its cost still logs this driver in. Returns
  `{:error, message}` for a memory cost the pinned library cannot express: it takes
  that cost as a power of two, and 100000 KiB has no exponent.
  """
  @spec derive(binary(), binary(), pos_integer(), pos_integer(), pos_integer(), pos_integer()) ::
          {:ok, binary()} | {:error, String.t()}
  def derive(password, salt, iterations, memory_kib, parallelism, length) do
    with {:ok, exponent} <- memory_exponent(memory_kib) do
      tag =
        Argon2.Base.hash_password(password, salt,
          t_cost: iterations,
          m_cost: exponent,
          parallelism: parallelism,
          argon2_type: @argon2id,
          format: :raw_hash,
          hashlen: length
        )

      {:ok, Base.decode16!(tag, case: :lower)}
    end
  end

  defp memory_exponent(memory_kib)
       when is_integer(memory_kib) and memory_kib > 0 and
              :erlang.band(memory_kib, memory_kib - 1) == 0 do
    {:ok, :math.log2(memory_kib) |> trunc()}
  end

  defp memory_exponent(memory_kib) do
    {:error,
     "Argon2id cannot derive at a memory cost of #{inspect(memory_kib)} KiB: the pinned " <>
       "argon2_elixir library takes that cost as a power of two, so 65536 (2^16) and " <>
       "131072 (2^17) KiB have one and 100000 KiB does not. Fix: set auth.argon2_memory " <>
       "on the node to a power of two inside the credential window, or use a driver " <>
       "built against an Argon2id library that takes any KiB."}
  end
end
