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

defmodule Hoarddb.Wire.Frame.Refusal do
  @moduledoc """
  A frame the codec will not read or write, and the one rule it broke.

  `refusal` names the rule, so a caller can answer the connection one way for a
  length that cannot hold a request ID and another for a version from the future;
  `message` names the fix in words a developer can act on.
  """

  defexception [:refusal, :message]

  @type refusal :: :length_too_small | :length_too_large | :bad_version | :truncated

  @type t :: %__MODULE__{refusal: refusal(), message: String.t()}
end

defmodule Hoarddb.Wire.Frame do
  @moduledoc """
  One ring frame: the version byte, the 4-byte little-endian length, the opcode, the
  16-byte request ID and the payload.

      +--------+-----------------+--------+------------------+-----------------+
      | Ver(1) | Length (4B LE)  | Op(1B) | Request ID (16B) | Payload (N B)   |
      +--------+-----------------+--------+------------------+-----------------+

  The length word counts the opcode, the request ID and the payload, and nothing
  else, so a frame is at least 17 and at most 32 MiB. `decode/1` judges the version
  and the length word from the first five bytes alone, so a length that lies never
  allocates a body.

  A frame never sends a bare string in an error: every refusal is a
  `Hoarddb.Wire.Frame.Refusal` carrying the rule it broke and what to do about it.
  """

  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.Frame.Refusal

  @protocol_version 1
  @header_size 22
  @min_length 17
  @prefix_size 5
  @max_length Map.fetch!(Constants.limits(), "MaxSubScanBody")
  @request_id_length Map.fetch!(Constants.limits(), "RequestIDLen")

  @enforce_keys [:length, :opcode, :request_id, :payload]
  defstruct [:length, :opcode, :request_id, :payload]

  @type t :: %__MODULE__{
          length: non_neg_integer(),
          opcode: non_neg_integer(),
          request_id: binary(),
          payload: binary()
        }

  @doc "The only protocol version there is."
  @spec protocol_version() :: 1
  def protocol_version, do: @protocol_version

  @doc "The header size: the version byte, the length word, the opcode and the request ID."
  @spec header_size() :: 22
  def header_size, do: @header_size

  @doc "The smallest legal length word: an opcode and a request ID, with no payload."
  @spec min_length() :: 17
  def min_length, do: @min_length

  @doc "The largest legal length word, 32 MiB; no body past it is read or written."
  @spec max_length() :: pos_integer()
  def max_length, do: @max_length

  @doc "The width of a request ID on the wire: the 16 bytes the server echoes back."
  @spec request_id_length() :: 16
  def request_id_length, do: @request_id_length

  @doc """
  Builds a frame from its parts: the opcode byte, the 16-byte request ID and the
  payload, which may be empty. The length word is computed from them.
  """
  @spec new(non_neg_integer(), binary(), binary()) :: t()
  def new(opcode, request_id, payload) do
    unless is_integer(opcode) and opcode in 0..255 do
      raise ArgumentError,
            "A frame opcode is one byte, 0 to 255, and #{inspect(opcode)} was given. " <>
              "Fix: pass the opcode byte from Hoarddb.Wire.Constants.opcodes/0."
    end

    unless is_binary(request_id) and byte_size(request_id) == @request_id_length do
      raise ArgumentError,
            "A request ID is #{@request_id_length} bytes, and #{inspect(request_id)} was " <>
              "given. Fix: pass the #{@request_id_length} bytes the server echoes back to " <>
              "correlate the answer."
    end

    unless is_binary(payload) do
      raise ArgumentError,
            "A frame payload is a binary, empty when the frame carries none, and " <>
              "#{inspect(payload)} was given. Fix: pass the encoded payload."
    end

    %__MODULE__{
      length: @min_length + byte_size(payload),
      opcode: opcode,
      request_id: request_id,
      payload: payload
    }
  end

  @doc """
  The whole frame on the wire: the version byte, the length word, the opcode, the
  request ID and the payload.
  """
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{opcode: opcode, request_id: request_id, payload: payload}) do
    length = @min_length + byte_size(payload)

    if length > @max_length do
      refuse(
        :length_too_large,
        "Frame length #{length} is over the #{@max_length}-byte (32 MiB) frame limit. " <>
          "Fix: split the request into smaller ones, or store a large value as a blob."
      )
    end

    <<@protocol_version, length::little-unsigned-32, opcode, request_id::binary, payload::binary>>
  end

  @doc """
  Reads one frame from its first byte, judging the version and the length word
  before any of the body is read. Bytes after the frame are ignored.
  """
  @spec decode(binary()) :: t()
  def decode(bytes) when is_binary(bytes) do
    size = byte_size(bytes)

    if size < @prefix_size do
      refuse(
        :truncated,
        "The frame is cut off: #{size} of the #{@prefix_size} bytes that carry the version " <>
          "and the length arrived. Fix: read the whole header before decoding a frame."
      )
    end

    <<version, length::little-unsigned-32, _body::binary>> = bytes

    if version != @protocol_version do
      refuse(
        :bad_version,
        "Frame version #{version} is not #{@protocol_version}. " <>
          "Fix: send version #{@protocol_version}, the only version this driver writes."
      )
    end

    if length < @min_length do
      refuse(
        :length_too_small,
        "Frame length #{length} is under #{@min_length}, the size of an opcode and a request " <>
          "ID. Fix: write the length of the opcode, the request ID and the payload, which is " <>
          "at least #{@min_length}."
      )
    end

    if length > @max_length do
      refuse(
        :length_too_large,
        "Frame length #{length} is over the #{@max_length}-byte (32 MiB) frame limit. " <>
          "Fix: split the request into smaller ones, or store a large value as a blob."
      )
    end

    total = @prefix_size + length

    if size < total do
      refuse(
        :truncated,
        "The frame is cut off: #{size} of #{total} bytes arrived. " <>
          "Fix: read the whole frame before decoding it."
      )
    end

    <<_prefix::binary-size(@prefix_size), opcode, request_id::binary-size(@request_id_length),
      payload::binary-size(length - @min_length), _trailing::binary>> = bytes

    %__MODULE__{
      length: length,
      opcode: opcode,
      request_id: request_id,
      payload: payload
    }
  end

  defp refuse(refusal, message), do: raise(Refusal, refusal: refusal, message: message)
end
