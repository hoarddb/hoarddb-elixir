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

defmodule Hoarddb.Wire.TypedValue do
  @moduledoc """
  One value of the wire form: a BSON type byte and the value's own bytes, with no
  field name and no enclosing document.

  An inserted field, an updated field, a document id and a guard term all ride as
  one of these. `from_bytes/1` is the one validator every one of them passes
  through, so a value the node could not read is refused before the frame is built.
  """

  alias Hoarddb.Bson.ProtocolError
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Wire.Keyed.Refusal

  # The value is judged as the single element of a document of its own, so the one
  # parser the driver has judges it by the rules it judges a received document by.
  # The wrapper is the 4-byte length, the type byte, the one-letter name and its
  # terminator, the value's own bytes, and the document's final terminator.
  @wrapper_name ?v
  @wrapper_overhead 7

  @enforce_keys [:type, :bytes]
  defstruct [:type, :bytes]

  @type t :: %__MODULE__{type: non_neg_integer(), bytes: binary()}

  @doc """
  Takes `bytes` as one typed value after checking that it is exactly one BSON
  value and nothing after it.

  The refusal names what is wrong with the bytes, because a caller that built them
  by hand needs to know which byte the reader stopped at.
  """
  @spec from_bytes(binary()) :: t()
  def from_bytes(<<>>) do
    raise Refusal,
      message:
        "A value is one BSON type byte and that value's bytes, and this one is empty. " <>
          "Fix: pass the type byte first, such as 0x02 for a string or 0x0A for null, " <>
          "then the value's bytes."
  end

  def from_bytes(<<type::8, rest::binary>> = bytes) do
    wrapper = <<
      byte_size(bytes) + @wrapper_overhead::little-32,
      type::8,
      @wrapper_name::8,
      0::8,
      rest::binary,
      0::8
    >>

    try do
      Reader.read(wrapper)
    rescue
      error in ProtocolError ->
        raise Refusal,
          message:
            "A value is one BSON type byte and that value's bytes, and these " <>
              "#{byte_size(bytes)} are not: #{Exception.message(error)} Fix: pass the " <>
              "value exactly as its type byte then the element's bytes, with nothing " <>
              "before or after it."
    end

    %__MODULE__{type: type, bytes: bytes}
  end
end
