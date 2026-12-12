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

defmodule Hoarddb.Wire.GetMany.Request do
  @moduledoc """
  One RING_GET_MANY payload: one client prologue and the reads it frames.
  """

  defstruct [:prologue, reads: []]

  @type t :: %__MODULE__{
          prologue: Hoarddb.Wire.Prologue.t() | nil,
          reads: [Hoarddb.Wire.KeyedRead.Read.t()]
        }
end

defmodule Hoarddb.Wire.GetMany do
  @moduledoc """
  The RING_GET_MANY payload: the client prologue, a count byte, then each key as a
  2-byte big-endian length and the body of a keyed read.

  The keys may name different buckets because each body carries its own header, and
  answer i belongs to `reads[i]`. A get-many reads whole documents only: get (129)
  or get_fields (137), with no expansion, and a key it will not read is refused here
  with its index named.
  """

  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.GetMany.Request
  alias Hoarddb.Wire.Intents
  alias Hoarddb.Wire.Keyed.Refusal
  alias Hoarddb.Wire.KeyedRead
  alias Hoarddb.Wire.KeyedRead.Read
  alias Hoarddb.Wire.Prologue

  @limits Constants.limits()
  @max_keys Map.fetch!(@limits, "MaxGetManyKeys")
  @max_payload Map.fetch!(@limits, "MaxSubScanBody")
  @request_id_len Map.fetch!(@limits, "RequestIDLen")

  # A frame's length counts its opcode and request id as well as the payload.
  @room @max_payload - 1 - @request_id_len

  @get 129
  @get_fields 137

  @doc """
  The payload of `request`: the prologue, a count byte and each key's length and
  body.

  Refuses a frame of no key or more than #{@max_keys}, a read that is not get or
  get_fields, a key that asks for expand, a body past the 2-byte length, and a frame
  over the ceiling.
  """
  @spec encode(Request.t()) :: binary()
  def encode(%Request{prologue: nil}) do
    raise Refusal,
      message:
        "A get-many opens with the 20-byte client prologue and this one carries none. " <>
          "Fix: set request.prologue to %Hoarddb.Wire.Prologue{}, whose epoch 0 asks " <>
          "the node to route the request."
  end

  def encode(%Request{prologue: %Prologue{} = prologue, reads: reads} = request) do
    Intents.check_get_many(request)
    check_reads!(reads)

    bodies =
      reads
      |> Enum.with_index()
      |> Enum.map(fn {read, index} -> key_body!(read, index, length(reads)) end)

    payload = [Prologue.encode(prologue), <<length(reads)::8>> | bodies]
    size = IO.iodata_length(payload)

    if size > @room do
      raise Refusal,
        message:
          "The get-many frame is #{size} bytes and a frame holds at most " <>
            "#{@max_payload} including its opcode and request id. Fix: split it into " <>
            "smaller frames."
    end

    IO.iodata_to_binary(payload)
  end

  defp check_reads!([]) do
    raise Refusal,
      message:
        "A get-many carries at least one key and this one carries none. Fix: send 1 " <>
          "to #{@max_keys} keys, or read one document with a keyed read."
  end

  defp check_reads!(reads) when is_list(reads) do
    if length(reads) > @max_keys do
      raise Refusal,
        message:
          "A get-many carries #{length(reads)} keys and the count is one byte, so at " <>
            "most #{@max_keys}. Fix: split it into frames of #{@max_keys} or fewer."
    end

    :ok
  end

  # A get-many reads whole documents, so a store read is refused by name; it does
  # not expand, so an expansion is refused rather than dropped from the body. What
  # the keyed read encoder refuses is re-raised with the key's index.
  defp key_body!(%Read{class: class}, index, count) when class not in [@get, @get_fields] do
    raise Refusal,
      message:
        "key #{index} of #{count} is read class #{class} and a get-many reads whole " <>
          "documents: get (129) or get_fields (137). Fix: read a store with a store " <>
          "list, or send a change as a batch."
  end

  defp key_body!(%Read{} = read, index, count) do
    if expands?(read) do
      raise Refusal,
        message:
          "key #{index} of #{count} asks for expand. A get-many does not expand; use " <>
            "a get with expand for one document, or a store list for a page."
    end

    body = read_body!(read, index, count)

    if byte_size(body) > 0xFFFF do
      raise Refusal,
        message:
          "key #{index} of #{count} is #{byte_size(body)} bytes and the 2-byte length " <>
            "holds at most 65535. Fix: ask for fewer field names."
    end

    [<<byte_size(body)::unsigned-big-16>>, body]
  end

  defp read_body!(read, index, count) do
    KeyedRead.body(read)
  rescue
    error in Refusal ->
      raise Refusal,
        message: "key #{index} of #{count}: #{error.message}"
  end

  defp expands?(%Read{options: nil}), do: false

  defp expands?(%Read{options: %{expand: expansions}}),
    do: is_list(expansions) and expansions != []

  defp expands?(%Read{}), do: false
end
