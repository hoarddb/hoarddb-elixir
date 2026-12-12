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

defmodule Hoarddb.Wire.ErrorFrame.Refusal do
  @moduledoc """
  An ERROR payload the codec will not read, with the fix in the message.

  Every refusal names the member it is about, so a caller reads which rule the
  payload broke rather than which byte failed.
  """

  defexception [:message]

  @type t :: %__MODULE__{message: String.t()}
end

defmodule Hoarddb.Wire.ErrorFrame do
  @moduledoc """
  The payload of an ERROR frame: the code, the server's message, the detail of
  the codes that define one, and for a keyed write what the server said about
  whether it was applied.

  The canonical layout is `code`, `message`, `detail`, then `write_outcome`, and
  an accepted payload writes back to the bytes it came from. The decode is
  lenient in two places a newer server needs: a member it does not know is
  carried through unchanged, and a code it does not list keeps its number and its
  message (as `UNKNOWN(n)`) instead of raising. The server's text is never
  replaced: it names the thing and the fix, and driver-spec section 1.4 forbids
  collapsing it.
  """

  import Bitwise

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Wire.Codes
  alias Hoarddb.Wire.ErrorFrame.Refusal
  alias Hoarddb.Wire.Reply.Payload

  @error_document "ringErrorDoc"
  @max_message_bytes 65_536
  @write_outcome_words ["not_applied", "applied", "unknown"]
  @double_exponent_mask 0x7FF0000000000000

  # The codes that define a detail document, and the table each is held to. A code
  # without a line here carries no detail; the server never writes one, and a
  # second spelling would be refused.
  @detail_document_by_code %{
    "NOT_FOUND" => "notFoundDetailDoc",
    "NOT_OWNER" => "notOwnerDetailDoc",
    "STALE_EPOCH" => "staleEpochDetailDoc",
    "OWNER_DOWN" => "ownerDownDetailDoc",
    "NO_QUORUM" => "noQuorumDetailDoc",
    "LEASE_LAPSED" => "leaseLapsedDetailDoc",
    "RF_UNSUPPORTED" => "rfUnsupportedDetailDoc"
  }

  @enforce_keys [
    :payload,
    :wire_code,
    :code,
    :code_name,
    :class,
    :message,
    :detail,
    :write_outcome
  ]
  defstruct [:payload, :wire_code, :code, :code_name, :class, :message, :detail, :write_outcome]

  @type t :: %__MODULE__{
          payload: Document.t(),
          wire_code: integer() | nil,
          code: integer(),
          code_name: String.t(),
          class: atom(),
          message: String.t(),
          detail: Document.t() | nil,
          write_outcome: String.t() | nil
        }

  @doc """
  Reads an ERROR payload.

  The refusal names the rule the payload broke and the fix. An absent or zero
  code reads as INTERNAL, and a code this driver does not list keeps its number
  and its message instead of raising.
  """
  @spec decode(binary()) :: t()
  def decode(payload) when is_binary(payload) do
    decode_payload(payload)
  rescue
    # The layout helpers raise the reply's refusal; an ERROR payload's refusal has
    # to be this module's, so a caller rescues the type it is decoding.
    error in Hoarddb.Wire.Reply.Refusal ->
      raise Refusal, message: error.message
  end

  @doc "The payload's bytes, in the wire's member order."
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{payload: payload}), do: Writer.write(payload)

  @doc "The whole decoded document, in the wire's member order."
  @spec payload(t()) :: Document.t()
  def payload(%__MODULE__{payload: payload}), do: payload

  @doc "The code as the server sent it, or nil when the payload omitted it."
  @spec wire_code(t()) :: integer() | nil
  def wire_code(%__MODULE__{wire_code: wire_code}), do: wire_code

  @doc "The effective code: INTERNAL when the payload says 0 or omits it."
  @spec code(t()) :: integer()
  def code(%__MODULE__{code: code}), do: code

  @doc "The code's name, or `UNKNOWN(n)` for a number this driver does not list."
  @spec code_name(t()) :: String.t()
  def code_name(%__MODULE__{code_name: code_name}), do: code_name

  @doc "The class of `code/1`, which is what a caller does next."
  @spec class(t()) :: atom()
  def class(%__MODULE__{class: class}), do: class

  @doc "The server's own text, verbatim: it names the thing that failed and the fix."
  @spec message(t()) :: String.t()
  def message(%__MODULE__{message: message}), do: message

  @doc "The detail document of a code that defines one, or nil."
  @spec detail(t()) :: Document.t() | nil
  def detail(%__MODULE__{detail: detail}), do: detail

  @doc """
  The write outcome word: not_applied, applied or unknown, or nil when the member
  is absent.
  """
  @spec write_outcome(t()) :: String.t() | nil
  def write_outcome(%__MODULE__{write_outcome: write_outcome}), do: write_outcome

  @doc """
  The value of the member `name`, or nil when the member is absent, for a member
  outside `ringErrorDoc`'s table that a newer server adds.
  """
  @spec member(t(), String.t()) :: Value.t() | nil
  def member(%__MODULE__{payload: payload}, name) do
    case Document.fetch(payload, name) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  defp decode_payload(payload) do
    document = Payload.read(payload, "An ERROR payload")
    refuse_problem(Payload.problem(document, Payload.spec(@error_document), allow_extra: true))

    wire_code = read_code(document)
    code = if wire_code in [nil, 0], do: Codes.internal(), else: wire_code

    frame = %__MODULE__{
      payload: document,
      wire_code: wire_code,
      code: code,
      code_name: Codes.describe(code),
      class: Codes.class_of(code),
      message: read_message(document),
      detail: read_detail(document, code),
      write_outcome: read_write_outcome(document)
    }

    Payload.canonical!(document, payload, "An ERROR payload")
    frame
  end

  # The code is judged as any numeric width (driver-spec section 1.4): a newer
  # server may write an int64 where today's writes an int32, and the driver reads
  # the number, not the width.
  defp read_code(document) do
    case Document.fetch(document, "code") do
      :error -> nil
      {:ok, value} -> code_number(value)
    end
  end

  defp code_number(%Value{type: :int32, payload: number}), do: check_code(number)
  defp code_number(%Value{type: :int64, payload: number}), do: check_code(number)

  defp code_number(%Value{type: :double, payload: bits}) do
    if band(bits, @double_exponent_mask) == @double_exponent_mask do
      refuse_code("is not a whole number")
    end

    <<number::float-64>> = <<bits::unsigned-64>>

    if number != :erlang.trunc(number) do
      refuse_code("is not a whole number")
    end

    check_code(:erlang.trunc(number))
  end

  defp code_number(%Value{type: type}) do
    raise Refusal,
      message:
        "the code of an ERROR payload is #{type}, not a number. Fix: write it as an int32 " <>
          "(an int64 or a double is read too), so the message reaches the caller."
  end

  defp check_code(number) when number >= 0 and number <= 0xFFFF, do: number

  defp check_code(number) do
    raise Refusal,
      message:
        "error code #{number} is outside 0 to 65535. Fix: send a code of the wire's table, " <>
          "such as 6 for UNAVAILABLE."
  end

  defp refuse_code(problem) do
    raise Refusal,
      message: "the code of an ERROR payload #{problem}. Fix: send the code as an int32."
  end

  defp read_message(document) do
    case Document.fetch(document, "message") do
      :error ->
        raise Refusal,
          message:
            "an ERROR payload needs a message string that names the thing and the fix. " <>
              "Fix: write \"message\" with the server's own text."

      {:ok, %Value{payload: message}} ->
        check_message(message)
    end
  end

  defp check_message(message) do
    size = byte_size(message)

    cond do
      size == 0 ->
        raise Refusal,
          message:
            "the message of an ERROR payload is empty. Fix: name the thing that failed and " <>
              "the fix, as the server does."

      size > @max_message_bytes ->
        raise Refusal,
          message:
            "the error message is #{size} bytes and at most #{@max_message_bytes} are " <>
              "taken. Fix: shorten it, keeping the thing and the fix."

      true ->
        message
    end
  end

  defp read_detail(document, code) do
    case Document.fetch(document, "detail") do
      :error ->
        nil

      {:ok, %Value{type: :document, payload: detail}} ->
        check_detail(detail, code)
    end
  end

  defp check_detail(detail, code) do
    code_name = Codes.describe(code)

    case Map.fetch(@detail_document_by_code, code_name) do
      {:ok, document_name} ->
        refuse_problem(Payload.problem(detail, Payload.spec(document_name), allow_extra: false))
        detail

      :error ->
        if Codes.name_of(code) != nil do
          raise Refusal,
            message:
              "#{code_name} has no detail shape, yet the payload carries one. Fix: send " <>
                "the message alone for #{code_name}."
        end

        # A code this driver does not list has a detail with no shape it knows: it
        # is kept, not guessed.
        detail
    end
  end

  defp read_write_outcome(document) do
    case Document.fetch(document, "write_outcome") do
      :error ->
        nil

      {:ok, %Value{payload: word}} ->
        if word in @write_outcome_words do
          word
        else
          raise Refusal,
            message:
              "write_outcome \"#{word}\" is not one of " <>
                "#{Enum.join(@write_outcome_words, ", ")}. Fix: send the word the server " <>
                "sent, or leave the member out when the server did not say."
        end
    end
  end

  defp refuse_problem(nil), do: :ok
  defp refuse_problem(problem), do: raise(Refusal, message: problem)
end
