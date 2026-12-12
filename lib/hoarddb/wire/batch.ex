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

defmodule Hoarddb.Wire.Batch.Request do
  @moduledoc """
  One RING_BATCH payload: one client prologue and the write operations it frames.
  """

  defstruct [:prologue, ops: []]

  @type t :: %__MODULE__{
          prologue: Hoarddb.Wire.Prologue.t() | nil,
          ops: [Hoarddb.Wire.Keyed.Write.t()]
        }
end

defmodule Hoarddb.Wire.Batch do
  @moduledoc """
  The RING_BATCH payload: the client prologue, a count byte, then each operation as
  the class byte, the 40-byte header and the class form of a keyed write.

  The prologue is written once because a frame is one routing decision and one
  deadline budget. An operation that is not a write, or one the keyed write encoder
  refuses, is refused here with its index named, so a caller learns which operation
  of the batch was wrong.
  """

  alias Hoarddb.Wire.Batch.Request
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.Intents
  alias Hoarddb.Wire.Keyed
  alias Hoarddb.Wire.Keyed.Refusal
  alias Hoarddb.Wire.Prologue

  @limits Constants.limits()
  @max_ops Map.fetch!(@limits, "MaxBatchOps")
  @max_payload Map.fetch!(@limits, "MaxSubScanBody")
  @request_id_len Map.fetch!(@limits, "RequestIDLen")
  @read_classes Constants.read_classes() |> Map.values()

  # A frame's length counts its opcode and request id as well as the payload.
  @room @max_payload - 1 - @request_id_len

  @doc """
  The payload of `request`: the prologue, a count byte and each operation's body.

  Refuses a batch of no operation or more than #{@max_ops}, a read class where a
  write belongs, an operation the keyed write encoder refuses, and a frame over the
  ceiling.
  """
  @spec encode(Request.t()) :: binary()
  def encode(%Request{prologue: nil}) do
    raise Refusal,
      message:
        "A batch opens with the 20-byte client prologue and this one carries none. " <>
          "Fix: set request.prologue to %Hoarddb.Wire.Prologue{}, whose epoch 0 asks " <>
          "the node to route the request."
  end

  def encode(%Request{prologue: %Prologue{} = prologue, ops: ops} = request) do
    Intents.check_batch(request)
    check_ops!(ops)

    bodies =
      ops
      |> Enum.with_index()
      |> Enum.map(fn {op, index} -> body!(op, index) end)

    payload = [Prologue.encode(prologue), <<length(ops)::8>> | bodies]
    size = IO.iodata_length(payload)

    if size > @room do
      raise Refusal,
        message:
          "The batch is #{size} bytes and a frame holds at most #{@max_payload} " <>
            "including its opcode and request id. Fix: split it into smaller batches."
    end

    IO.iodata_to_binary(payload)
  end

  defp check_ops!([]) do
    raise Refusal,
      message:
        "A batch carries at least one write and this one carries none. Fix: send 1 " <>
          "to #{@max_ops} write operations, or use a keyed write for a single one."
  end

  defp check_ops!(ops) when is_list(ops) do
    if length(ops) > @max_ops do
      raise Refusal,
        message:
          "A batch carries #{length(ops)} writes and the count is one byte, so at " <>
            "most #{@max_ops}. Fix: split it into batches of #{@max_ops} or fewer."
    end

    :ok
  end

  # A batch frames writes only; a read has its own frame, so it is refused by name
  # rather than framed with a class a batch never carries. What the keyed write
  # encoder refuses is re-raised with the operation's index, so a caller learns
  # which operation of the batch was wrong.
  defp body!(%{class: class}, index) when class in @read_classes do
    raise Refusal,
      message:
        "Operation #{index} of the batch is read class #{class} and a batch carries " <>
          "writes only. Fix: send each read as its own RING_KEYED."
  end

  defp body!(op, index) do
    try do
      Keyed.body(op)
    rescue
      error in Refusal ->
        raise Refusal,
          message: "Operation #{index} of the batch is not one the wire writes: #{error.message}"
    end
  end
end
