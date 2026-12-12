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

defmodule Hoarddb.Wire.Prologue do
  @moduledoc """
  The 20-byte client prologue every keyed payload opens with: the epoch and state
  sequence of the client's routing table, then the deadline the owner's
  write-concern wait runs to.

  Epoch 0 asks the node to route the request, and a deadline of 0 is no deadline.
  All three are big-endian on the wire.
  """

  import Bitwise, only: [<<<: 2]

  defstruct epoch: 0, state_seq: 0, deadline_ms: 0

  @type t :: %__MODULE__{
          epoch: non_neg_integer(),
          state_seq: non_neg_integer(),
          deadline_ms: non_neg_integer()
        }

  @doc "The 20 bytes the wire carries, big-endian."
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{} = prologue) do
    <<unsigned(prologue.epoch, 64, "epoch")::unsigned-big-64,
      unsigned(prologue.state_seq, 64, "state_seq")::unsigned-big-64,
      unsigned(prologue.deadline_ms, 32, "deadline_ms")::unsigned-big-32>>
  end

  # The three members are unsigned on the wire, so a negative or oversized value
  # has no bytes at all and is named before the first one is written.
  defp unsigned(value, bits, member) do
    limit = (1 <<< bits) - 1

    unless is_integer(value) and value >= 0 and value <= limit do
      raise ArgumentError,
            "The prologue's #{member} is #{inspect(value)}, and the wire carries it as an " <>
              "unsigned #{bits}-bit number, 0 to #{limit}. Fix: pass the #{member} the " <>
              "routing table gave, or 0 for none."
    end

    value
  end
end
