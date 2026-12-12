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

defmodule Hoarddb.Wire.Reply.Refusal do
  @moduledoc """
  A reply the codec will not read, with the fix in the message.

  Every refusal names the member it is about, so a caller reads which rule the
  payload broke rather than which byte failed.
  """

  defexception [:message]

  @type t :: %__MODULE__{message: String.t()}
end

defmodule Hoarddb.Wire.Reply.Position do
  @moduledoc """
  The record position a reply names: the epoch, then the sequence inside it.

  The wire writes it as one string, `epoch:seq` in plain decimal with no leading
  zero; this struct is that string read into two numbers, and `text/1` is the
  string written back.
  """

  @enforce_keys [:epoch, :seq]
  defstruct [:epoch, :seq]

  @type t :: %__MODULE__{epoch: non_neg_integer(), seq: non_neg_integer()}

  @doc "The wire's plain decimal form, `epoch:seq`, with no leading zero."
  @spec text(t()) :: String.t()
  def text(%__MODULE__{epoch: epoch, seq: seq}), do: "#{epoch}:#{seq}"
end

defimpl String.Chars, for: Hoarddb.Wire.Reply.Position do
  @doc "The wire's plain decimal form, `epoch:seq`, with no leading zero."
  def to_string(position), do: Hoarddb.Wire.Reply.Position.text(position)
end

defmodule Hoarddb.Wire.Reply.Answer do
  @moduledoc """
  One operation's answer inside a batch reply: a reply or an error, exactly one.

  `reply` is a `Hoarddb.Wire.Reply` and `error` a `Hoarddb.Wire.ErrorFrame`; the
  field the answer does not carry is nil.
  """

  defstruct [:reply, :error]

  @type t :: %__MODULE__{
          reply: Hoarddb.Wire.Reply.t() | nil,
          error: Hoarddb.Wire.ErrorFrame.t() | nil
        }
end

defmodule Hoarddb.Wire.Reply.Payload do
  @moduledoc """
  The shapes the wire's canonical documents are held to, shared by the reply and
  error decoders.

  `problem/3` answers what is wrong with a document against a table of
  `ring-constants.json`, or nil when it fits: each declared member is of its
  type, the declared members are in the table's order, and, unless
  `allow_extra: true` is passed, no member is outside the table. `read/2`,
  `binary_of/1`, `canonical!/3`, `position/1` and `double_of/1` raise
  `Hoarddb.Wire.Reply.Refusal` with the fix in the message; the error frame
  translates that into its own refusal type.
  """

  import Bitwise

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.ProtocolError
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.Reply.Position
  alias Hoarddb.Wire.Reply.Refusal

  @documents Constants.documents() |> Map.new(&{&1["name"], &1})
  @int64_max 9_223_372_036_854_775_807
  @double_exponent_mask 0x7FF0000000000000

  @doc """
  The document table `name` of `ring-constants.json`.

  An unknown table is a programming error, not a payload error, so it raises
  `ArgumentError`: the tables are the driver's own and a test pins every one.
  """
  @spec spec(String.t()) :: map()
  def spec(name) when is_binary(name) do
    case Map.fetch(@documents, name) do
      {:ok, spec} ->
        spec

      :error ->
        raise ArgumentError,
              "The ring constants have no document named #{inspect(name)}. Fix: use a table " <>
                "ring-constants.json declares, or add it to ring-constants.json and the " <>
                "constants module."
    end
  end

  @doc """
  What is wrong with `document` against `spec`, or nil when it fits: each
  declared member is of its type, the declared members are in the table's order,
  and, unless `allow_extra: true` is passed, no member is outside the table.
  """
  @spec problem(Document.t(), map(), keyword()) :: String.t() | nil
  def problem(%Document{} = document, spec, opts \\ []) do
    allow_extra = Keyword.get(opts, :allow_extra, false)
    members = spec["members"]
    walk(Document.to_list(document), members, spec["name"], allow_extra, -1)
  end

  @doc """
  The document the bytes hold, as one whole document with nothing after it.

  `what` names the document in a refusal, such as "A ring reply", so a caller
  reads which payload the reader stopped in.
  """
  @spec read(binary(), String.t()) :: Document.t()
  def read(bytes, what) when is_binary(bytes) and is_binary(what) do
    Reader.read(bytes)
  rescue
    error in ProtocolError ->
      raise Refusal, message: "#{what} is not a BSON document: #{Exception.message(error)}"
  end

  @doc "The bytes of a binary value."
  @spec binary_of(Value.t()) :: binary()
  def binary_of(%Value{type: :binary, payload: {_sub_type, bytes}}), do: bytes

  def binary_of(%Value{type: type}) do
    raise Refusal,
      message:
        "A binary member is #{type}, not binary. Fix: write the member's bytes with BSON " <>
          "type 0x05."
  end

  @doc """
  Refuses the document unless it writes back to `payload`, the bytes it came
  from: the members in the table's order, each once, and no member written where
  the wire leaves it out.
  """
  @spec canonical!(Document.t(), binary(), String.t()) :: :ok
  def canonical!(%Document{} = document, payload, what) when is_binary(payload) do
    if Writer.write(document) != payload do
      raise Refusal,
        message:
          "#{what} does not have the canonical layout: its members are out of order, one " <>
            "is repeated, or one is written where the wire leaves it out. Fix: write the " <>
            "members in the document table's order, each once, and leave an absent member " <>
            "out rather than sending its zero."
    end

    :ok
  end

  @doc """
  Reads the `epoch:seq` text of a position, in plain decimal with no leading
  zero.
  """
  @spec position(String.t()) :: Position.t()
  def position(text) when is_binary(text) do
    case String.split(text, ":") do
      [epoch_text, seq_text] ->
        if decimal?(epoch_text) and decimal?(seq_text) do
          position = %Position{
            epoch: String.to_integer(epoch_text),
            seq: String.to_integer(seq_text)
          }

          check_position(position, text)
        else
          refuse_position(text)
        end

      _not_two_numbers ->
        refuse_position(text)
    end
  end

  @doc """
  The number a double value carries.

  BSON writes NaN and the two infinities; Elixir has no float for any of them, so
  this accessor refuses one by name instead of answering a number that is not the
  value. A reply's doubles are counts and distances, which are finite.
  """
  @spec double_of(Value.t()) :: float()
  def double_of(%Value{type: :double, payload: bits}) do
    if band(bits, @double_exponent_mask) == @double_exponent_mask do
      raise Refusal,
        message:
          "A double value is NaN or an infinity, which Elixir has no float for. Fix: read " <>
            "the exact bits with the member accessor when you need them; a reply's score " <>
            "or distance is finite."
    end

    <<number::float-64>> = <<bits::unsigned-64>>
    number
  end

  def double_of(%Value{type: type}) do
    raise Refusal,
      message:
        "A double value is #{type}, not a double. Fix: write the member's number with BSON " <>
          "type 0x01, the 64 bits of its IEEE 754 encoding."
  end

  defp check_position(%Position{epoch: epoch} = position, text) do
    if epoch > @int64_max do
      raise Refusal,
        message:
          "position \"#{text}\" has an epoch above the BSON int64 range. Fix: report the " <>
            "value; a node cannot reach it."
    end

    if Position.text(position) != text do
      raise Refusal,
        message:
          "position \"#{text}\" is not in the plain decimal form the wire writes. Fix: " <>
            "write it as epoch:seq with no leading zero, such as 41:98213."
    end

    position
  end

  defp decimal?(text) when is_binary(text) and text != "" do
    Enum.all?(String.to_charlist(text), &(&1 in ?0..?9))
  end

  defp decimal?(_text), do: false

  defp refuse_position(text) do
    raise Refusal,
      message:
        "position #{inspect(text)} is not epoch:seq in plain decimal, for example 41:98213. " <>
          "Fix: send the position the owner answered the write with, as two whole numbers."
  end

  defp walk([], _members, _spec_name, _allow_extra, _previous), do: nil

  defp walk([{name, value} | rest], members, spec_name, allow_extra, previous) do
    case Enum.find_index(members, &(&1["name"] == name)) do
      nil ->
        if allow_extra do
          walk(rest, members, spec_name, allow_extra, previous)
        else
          "a #{spec_name} document carries the member \"#{name}\", which is not one of its " <>
            "fields. Fix: write only the members the table declares."
        end

      position when position < previous ->
        "a #{spec_name} document does not have the canonical layout: \"#{name}\" is out of " <>
          "order. Fix: write its members in the order #{spec_name} declares."

      position ->
        declared = Enum.at(members, position)

        case value_problem(value, declared, "the #{spec_name} member \"#{name}\"") do
          nil -> walk(rest, members, spec_name, allow_extra, position)
          problem -> problem
        end
    end
  end

  defp value_problem(_value, %{"type" => "any"}, _what), do: nil

  defp value_problem(%Value{type: actual} = value, %{"type" => word} = declared, what) do
    expected = bson_type(word)

    cond do
      actual != expected ->
        "#{what} is #{actual} and the wire writes #{word}. Fix: read it as the type " <>
          "ring-constants.json declares, and write it back the same way."

      actual != :array ->
        nil

      declared["element"] == nil ->
        "#{what} is an array and the table declares no element type. Fix: declare the " <>
          "element type in ring-constants.json."

      true ->
        element_problem(value, declared, what)
    end
  end

  defp element_problem(%Value{payload: items}, declared, what) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while(nil, fn {item, index}, _problem ->
      case element_value_problem(item, declared, "#{what}[#{index}]") do
        nil -> {:cont, nil}
        problem -> {:halt, problem}
      end
    end)
  end

  defp element_value_problem(
         %Value{type: :document, payload: document},
         %{"element" => "document"} = declared,
         element
       ) do
    case declared["element_document"] do
      nil ->
        "#{element} is a document and the table names no document for these elements. " <>
          "Fix: name it in ring-constants.json."

      document_name ->
        problem(document, spec(document_name), allow_extra: false)
    end
  end

  defp element_value_problem(%Value{type: type}, %{"element" => "document"}, element) do
    "#{element} is #{type} and the wire writes a document. Fix: write each element as a " <>
      "document."
  end

  defp element_value_problem(%Value{type: type}, %{"element" => word}, element) do
    expected = bson_type(word)

    if type == expected do
      nil
    else
      "#{element} is #{type} and the wire writes #{word}. Fix: write one #{word} per element."
    end
  end

  defp bson_type("string"), do: :string
  defp bson_type("bool"), do: :boolean
  defp bson_type("int32"), do: :int32
  defp bson_type("int64"), do: :int64
  defp bson_type("double"), do: :double
  defp bson_type("binary"), do: :binary
  defp bson_type("array"), do: :array
  defp bson_type("document"), do: :document

  defp bson_type(word) do
    raise ArgumentError,
          "ring-constants.json names the type #{inspect(word)}, which this reader does not " <>
            "know. Fix: add it here, with the BSON type it stands for."
  end
end

defmodule Hoarddb.Wire.Reply do
  @moduledoc """
  The RING_REPLY document: the success answer to every ring request, and the
  answers of RING_TOPOLOGY and RING_ADMIN in the same shape.

  The decode is strict about the layout and lenient about members it does not
  know: the members `ring-constants.json`'s `RingReplyDoc` table declares must be
  in the table's order and of its types, a batch's answers must be answers, and
  the document is accepted only if it writes back to the bytes it came from. A
  member outside the table (an admin reply's own fields) is decoded and written
  back unchanged; its typed accessors arrive with the admin verbs in phase 2.

  Every accessor answers the member the row wrote, or nil (an empty list, or
  false) where the wire leaves the member out. A reply never guesses a default
  the server did not send.
  """

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.ErrorFrame
  alias Hoarddb.Wire.Reply.Answer
  alias Hoarddb.Wire.Reply.Payload
  alias Hoarddb.Wire.Reply.Position
  alias Hoarddb.Wire.Reply.Refusal

  @reply_document "RingReplyDoc"
  @answer_document "ringAnswer"
  @lease_length 16
  @max_after Constants.limits()["MaxAfter"]
  @max_batch_ops Constants.limits()["MaxBatchOps"]
  @max_key_bytes Constants.limits()["MaxVerbKeyBytes"]
  @write_outcomes ["applied", "applied_degraded", "not_applied", "unknown"]
  @batch_members ["outcome", "answers", "epoch", "state_seq"]

  @enforce_keys [:payload, :answers]
  defstruct [:payload, answers: []]

  @type t :: %__MODULE__{payload: Document.t(), answers: [Answer.t()]}

  @doc """
  Reads a RING_REPLY payload.

  The refusal names the rule the payload broke and the fix, and happens before a
  member is handed to a caller.
  """
  @spec decode(binary()) :: t()
  def decode(payload) when is_binary(payload), do: decode_payload(payload, false)

  defp decode_payload(payload, nested) do
    document = Payload.read(payload, "A ring reply")
    refuse_problem(Payload.problem(document, Payload.spec(@reply_document), allow_extra: true))
    refuse_nested_batch(document, nested)

    reply = %__MODULE__{payload: document, answers: decode_answers(document)}
    validate(reply)
    Payload.canonical!(document, payload, "A ring reply")
    reply
  end

  # Refused before the answers are decoded: a batch nested in a batch must not be
  # followed down, or a payload of a thousand nested answers would recurse a
  # thousand deep.
  defp refuse_nested_batch(_document, false), do: :ok

  defp refuse_nested_batch(document, true) do
    if Document.fetch(document, "answers") != :error or
         Document.fetch(document, "outcome") != :error do
      raise Refusal,
        message:
          "an answer of a batch reply is itself a batch reply. Fix: a batch does not " <>
            "nest; send the operations as one batch."
    end
  end

  @doc "The payload's bytes, in the wire's member order."
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{payload: payload}), do: Writer.write(payload)

  @doc "The whole decoded document, in the wire's member order."
  @spec payload(t()) :: Document.t()
  def payload(%__MODULE__{payload: payload}), do: payload

  @doc """
  The value of the member `name`, or nil when the member is absent.

  This is the escape hatch for a member outside `RingReplyDoc`'s table, such as
  an admin reply's own fields, which this step keeps unchanged.
  """
  @spec member(t(), String.t()) :: Value.t() | nil
  def member(%__MODULE__{payload: payload}, name), do: value(payload, name)

  @doc "The write outcome word, absent on a read."
  @spec write_outcome(t()) :: String.t() | nil
  def write_outcome(reply), do: text(reply.payload, "write_outcome")

  @doc "How many copies confirmed the write, absent when the server did not say."
  @spec copies_confirmed(t()) :: integer() | nil
  def copies_confirmed(reply), do: integer(reply.payload, "copies_confirmed")

  @doc "The node id that ordered the write."
  @spec served_by(t()) :: String.t() | nil
  def served_by(reply), do: text(reply.payload, "served_by")

  @doc "The position the write took, as epoch:seq."
  @spec position(t()) :: Position.t() | nil
  def position(reply) do
    case value(reply.payload, "position") do
      nil -> nil
      %Value{payload: text} -> Payload.position(text)
    end
  end

  @doc "The `_id_` value the insert used, or nil when the reply carries none."
  @spec id(t()) :: Value.t() | nil
  def id(reply), do: value(reply.payload, "id")

  @doc "Whether a pop, take, get or peek found an element or document."
  @spec found(t()) :: boolean() | nil
  def found(reply), do: flag_or_nil(reply.payload, "found")

  @doc "The popped, taken, peeked or claimed elements; an empty list when absent."
  @spec elements(t()) :: [binary()]
  def elements(reply), do: binaries(reply.payload, "elements")

  @doc "The element keys or entry ids, parallel to the elements."
  @spec keys(t()) :: [String.t()]
  def keys(reply), do: strings(reply.payload, "keys")

  @doc "The heap priorities, parallel to the keys."
  @spec priorities(t()) :: [integer()]
  def priorities(reply), do: integers(reply.payload, "priorities")

  @doc "The nearest scores, parallel to the elements."
  @spec scores(t()) :: [float()]
  def scores(reply) do
    case value(reply.payload, "scores") do
      nil -> []
      %Value{payload: items} -> Enum.map(items, &Payload.double_of/1)
    end
  end

  @doc "The nearest's count of elements scored."
  @spec scanned(t()) :: integer() | nil
  def scanned(reply), do: integer(reply.payload, "scanned")

  @doc "The nearest's count of elements without the vector field."
  @spec skipped(t()) :: integer() | nil
  def skipped(reply), do: integer(reply.payload, "skipped")

  @doc """
  The list page's records, concatenated: each
  `[slot:2 BE][uvarint idlen][encID][uvarint bodylen][body]`, or nil when the
  reply carries none.
  """
  @spec entries(t()) :: binary() | nil
  def entries(reply), do: binary(reply.payload, "entries")

  @doc "The 16-byte lease id of a claim, or nil."
  @spec lease(t()) :: binary() | nil
  def lease(reply), do: binary(reply.payload, "lease")

  @doc "A store count's number of elements, or nil."
  @spec count(t()) :: integer() | nil
  def count(reply), do: integer(reply.payload, "count")

  @doc "Whether another page of a store list exists."
  @spec more(t()) :: boolean()
  def more(reply), do: flag(reply.payload, "more")

  @doc "The store list resume point, or nil."
  @spec cursor(t()) :: binary() | nil
  def cursor(reply), do: binary(reply.payload, "cursor")

  @doc "Whether the answer came from the dedupe window."
  @spec deduped(t()) :: boolean()
  def deduped(reply), do: flag(reply.payload, "deduped")

  @doc "Why a write was not applied; the guard reason today."
  @spec reason(t()) :: String.t() | nil
  def reason(reply), do: text(reply.payload, "reason")

  @doc "The declared name of the first guarded field that differed."
  @spec guard_field(t()) :: String.t() | nil
  def guard_field(reply), do: text(reply.payload, "guard_field")

  @doc "The document as applied, returned or refused, as BSON bytes, or nil."
  @spec document(t()) :: binary() | nil
  def document(reply), do: binary(reply.payload, "document")

  @doc "A deduped retry whose recorded document was too large to repeat."
  @spec document_truncated(t()) :: boolean()
  def document_truncated(reply), do: flag(reply.payload, "document_truncated")

  @doc "The node's epoch, so a driver can see its view is stale."
  @spec epoch(t()) :: integer() | nil
  def epoch(reply), do: integer(reply.payload, "epoch")

  @doc "The node's state sequence, so a driver can see its view is stale."
  @spec state_seq(t()) :: integer() | nil
  def state_seq(reply), do: integer(reply.payload, "state_seq")

  @doc "The whole batch's outcome: ok or partial."
  @spec outcome(t()) :: String.t() | nil
  def outcome(reply), do: text(reply.payload, "outcome")

  @doc "The batch answers, exactly one per operation, in request order."
  @spec answers(t()) :: [Answer.t()]
  def answers(%__MODULE__{answers: answers}), do: answers

  @doc "The far documents an expanded read returned, each a whole BSON document."
  @spec expanded(t()) :: [binary()]
  def expanded(reply), do: binaries(reply.payload, "expanded")

  @doc "How many expanded far documents a where excluded."
  @spec expand_filtered(t()) :: integer() | nil
  def expand_filtered(reply), do: integer(reply.payload, "expand_filtered")

  @doc "Which copy answered an expanded read: local or owner."
  @spec served_from(t()) :: String.t() | nil
  def served_from(reply), do: text(reply.payload, "served_from")

  @doc "The BSON document an aggregate read answers with, or nil."
  @spec aggregate(t()) :: binary() | nil
  def aggregate(reply), do: binary(reply.payload, "aggregate")

  defp decode_answers(document) do
    case Document.fetch(document, "answers") do
      :error -> []
      {:ok, %Value{payload: items}} -> Enum.map(items, &decode_answer/1)
    end
  end

  # The outer problem check already held each element to ringAnswer's table; the
  # check is repeated here so the answer's own refusal names the answer.
  defp decode_answer(%Value{type: :document, payload: answer}) do
    refuse_problem(Payload.problem(answer, Payload.spec(@answer_document), allow_extra: false))
    has_reply = Document.fetch(answer, "reply") != :error
    has_error = Document.fetch(answer, "error") != :error

    if has_reply == has_error do
      raise Refusal,
        message:
          "An answer of a batch reply carries a reply or an error, exactly one. Fix: write " <>
            "\"reply\" with the answer's RING_REPLY payload, or \"error\" with its ERROR " <>
            "payload, and never both."
    end

    {:ok, member} = Document.fetch(answer, if(has_reply, do: "reply", else: "error"))
    bytes = Payload.binary_of(member)

    if has_reply do
      %Answer{reply: decode_payload(bytes, true), error: nil}
    else
      %Answer{reply: nil, error: ErrorFrame.decode(bytes)}
    end
  end

  # Every member the row can carry is read once here, so a wrong shape is refused
  # at the decode rather than at the caller that first touches the member.
  defp validate(reply) do
    write_outcome = write_outcome(reply)
    reason = reason(reply)
    position = position(reply)
    copies = copies_confirmed(reply)
    guard_field = guard_field(reply)
    document = document(reply)

    check_write_outcome(write_outcome, reason, position, copies)
    check_guard_field(guard_field, reason)
    check_document(document, write_outcome)
    check_truncation(reply, document)
    check_counts(reply)
    check_lease(reply)
    check_cursor(reply)
    check_parallel(reply)
    check_nearest(reply)
    check_documents(reply)
    check_served_from(reply)
    check_batch(reply)
  end

  defp check_write_outcome(nil, reason, _position, _copies) do
    if reason != nil do
      raise Refusal,
        message:
          "reason \"#{reason}\" is set on a reply with no write_outcome. Fix: send reason " <>
            "only with write_outcome not_applied, where the reply returns the refused " <>
            "write's document instead of a position."
    end
  end

  defp check_write_outcome(outcome, reason, position, copies) when outcome in @write_outcomes do
    if outcome == "not_applied" do
      if reason == nil do
        raise Refusal,
          message:
            "write_outcome not_applied carries no reason. Fix: send reason \"guard\" with " <>
              "it, because a guard that did not hold is a successful reply with no position."
      end

      if position != nil or copies != nil do
        raise Refusal,
          message:
            "write_outcome not_applied carries a position or copies_confirmed. Fix: send " <>
              "neither, because the owner refused the write and took no position."
      end
    else
      if reason != nil do
        raise Refusal,
          message:
            "reason \"#{reason}\" is set on a reply with write_outcome #{outcome}. Fix: " <>
              "send reason only with write_outcome not_applied, where the reply returns " <>
              "the refused write's document instead of a position."
      end
    end
  end

  defp check_write_outcome(outcome, _reason, _position, _copies) do
    raise Refusal,
      message:
        "write_outcome \"#{outcome}\" is not applied, applied_degraded, not_applied or " <>
          "unknown. Fix: send one of those four words, or leave the member out on a read."
  end

  defp check_guard_field(nil, _reason), do: :ok

  defp check_guard_field(guard_field, reason) do
    if reason == nil do
      raise Refusal,
        message:
          "guard_field \"#{guard_field}\" is set with no reason. Fix: send guard_field " <>
            "only with reason, naming the first guarded field that differed."
    end
  end

  defp check_document(nil, _write_outcome), do: :ok

  defp check_document(document, write_outcome) do
    if write_outcome == nil do
      raise Refusal,
        message:
          "the document member is set on a reply with no write_outcome. Fix: send a " <>
            "document only on an applied, applied_degraded, not_applied or unknown reply."
    end

    Payload.read(document, "the document member")
  end

  defp check_truncation(reply, document) do
    if document_truncated(reply) and (not deduped(reply) or document != nil) do
      raise Refusal,
        message:
          "document_truncated is set with a document or without deduped. Fix: send " <>
            "document_truncated only on a deduped retry whose recorded document was too " <>
            "large to repeat, and then no document."
    end
  end

  defp check_counts(reply) do
    non_negative(copies_confirmed(reply), "copies_confirmed")
    non_negative(count(reply), "count")
    non_negative(epoch(reply), "epoch")
    non_negative(state_seq(reply), "state_seq")
    non_negative(scanned(reply), "scanned")
    non_negative(skipped(reply), "skipped")
    non_negative(expand_filtered(reply), "expand_filtered")
  end

  defp non_negative(nil, _name), do: :ok

  defp non_negative(number, name) do
    if number < 0 do
      raise Refusal,
        message:
          "#{name} is #{number} and a count is 0 or more. Fix: send the count the node " <>
            "holds, not a negative."
    end
  end

  defp check_lease(reply) do
    lease = lease(reply)

    if lease != nil and byte_size(lease) != @lease_length do
      raise Refusal,
        message:
          "lease is #{byte_size(lease)} bytes and a lease id is #{@lease_length}: " <>
            "[deadline:8][nonce:8]. Fix: send the 16 bytes of the lease the claim returned."
    end
  end

  defp check_cursor(reply) do
    cursor = cursor(reply)

    if cursor != nil and byte_size(cursor) > @max_after do
      raise Refusal,
        message:
          "cursor is #{byte_size(cursor)} bytes and a store list resume point is at most " <>
            "#{@max_after}. Fix: page smaller, so the resume point fits."
    end
  end

  defp check_parallel(reply) do
    keys = keys(reply)
    elements = elements(reply)

    parallel(length(keys), length(elements), "keys", "elements")
    parallel(length(priorities(reply)), length(keys), "priorities", "keys")
    parallel(length(scores(reply)), length(elements), "scores", "elements")

    for key <- keys do
      size = byte_size(key)

      if size < 1 or size > @max_key_bytes do
        raise Refusal,
          message:
            "An element key is #{size} bytes and a key is 1 to #{@max_key_bytes}. Fix: " <>
              "read the answer as the server wrote it, and report the request id if it repeats."
      end
    end
  end

  defp parallel(count, other, _name, _other_name) when count == 0 or other == 0, do: :ok

  defp parallel(count, count, _name, _other_name), do: :ok

  defp parallel(count, other, name, other_name) do
    raise Refusal,
      message:
        "#{name} has #{count} entries and #{other_name} has #{other}. Fix: send one " <>
          "#{String.trim_trailing(name, "s")} per element of #{other_name}, or leave " <>
          "#{name} out."
  end

  defp check_nearest(reply) do
    scanned = scanned(reply)
    skipped = skipped(reply)

    if scanned == nil != (skipped == nil) do
      raise Refusal,
        message:
          "scanned and skipped do not go together. Fix: a nearest reply sends both counts " <>
            "or neither."
    end

    if scores(reply) != [] and scanned == nil do
      raise Refusal,
        message:
          "scores are set without scanned and skipped. Fix: a nearest reply sends the two " <>
            "counts with its scores."
    end
  end

  defp check_documents(reply) do
    Enum.each(expanded(reply), &Payload.read(&1, "an expanded document"))

    case aggregate(reply) do
      nil -> :ok
      aggregate -> Payload.read(aggregate, "the aggregate member")
    end
  end

  defp check_served_from(reply) do
    case served_from(reply) do
      nil ->
        :ok

      served_from when served_from in ["local", "owner"] ->
        :ok

      served_from ->
        raise Refusal,
          message:
            "served_from is \"#{served_from}\" and an expanded read is served by the local " <>
              "copy or the owner. Fix: send \"local\", \"owner\" or leave it out."
    end
  end

  # A batch reply carries answers, its outcome and its epoch/state_seq, and
  # nothing else: a lone reply inside it would be a second spelling of the same
  # answer, and a batch inside a batch does not nest.
  defp check_batch(reply) do
    answers = reply.answers
    outcome = outcome(reply)

    if answers == [] do
      if outcome != nil do
        raise Refusal,
          message:
            "outcome \"#{outcome}\" is set on a reply with no answers. Fix: send outcome " <>
              "only on a RING_BATCH reply, with its 1 to #{@max_batch_ops} answers."
      end
    else
      if length(answers) > @max_batch_ops do
        raise Refusal,
          message:
            "a batch reply carries #{length(answers)} answers and at most " <>
              "#{@max_batch_ops} fit. Fix: send fewer operations in the batch."
      end

      refused = Enum.count(answers, &(&1.error != nil))
      expected = if refused == 0, do: "ok", else: "partial"

      if outcome != expected do
        raise Refusal,
          message:
            "a batch reply with #{length(answers)} answers, #{refused} of them errors, has " <>
              "outcome \"#{outcome || "(absent)"}\" and the wire writes \"#{expected}\". " <>
              "Fix: send outcome \"#{expected}\", or check that each answer is the one the " <>
              "operation would have had alone."
      end

      for {name, _value} <- Document.to_list(reply.payload), name not in @batch_members do
        raise Refusal,
          message:
            "a batch reply carries the member \"#{name}\" beside answers, epoch and " <>
              "state_seq. Fix: a batch reply carries only those four members; the " <>
              "operations' replies ride inside the answers."
      end
    end
  end

  defp refuse_problem(nil), do: :ok
  defp refuse_problem(problem), do: raise(Refusal, message: problem)

  defp value(%Document{} = document, name) do
    case Document.fetch(document, name) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  defp text(document, name) do
    case value(document, name) do
      nil -> nil
      %Value{payload: text} -> text
    end
  end

  defp integer(document, name) do
    case value(document, name) do
      nil -> nil
      %Value{payload: number} -> number
    end
  end

  defp flag(document, name) do
    case value(document, name) do
      nil -> false
      %Value{payload: flag} -> flag
    end
  end

  defp flag_or_nil(document, name) do
    case value(document, name) do
      nil -> nil
      %Value{payload: flag} -> flag
    end
  end

  defp binary(document, name) do
    case value(document, name) do
      nil -> nil
      value -> Payload.binary_of(value)
    end
  end

  defp binaries(document, name) do
    case value(document, name) do
      nil -> []
      %Value{payload: items} -> Enum.map(items, &Payload.binary_of/1)
    end
  end

  defp strings(document, name) do
    case value(document, name) do
      nil -> []
      %Value{payload: items} -> Enum.map(items, & &1.payload)
    end
  end

  defp integers(document, name) do
    case value(document, name) do
      nil -> []
      %Value{payload: items} -> Enum.map(items, & &1.payload)
    end
  end
end

defmodule Hoarddb.Wire.ClusterProbeReply do
  @moduledoc """
  The CLUSTER_PROBE_REPLY payload: the node-to-node envelope, then the probe
  answer.

  A control message is not scoped to a slot or a database, so the envelope's
  slot and database id are zero and only the two defined flag bits may be set.
  The reply echoes the probe's nonce, adds the member state byte and the state
  sequence the node has applied.
  """

  alias Hoarddb.Wire.Reply.Refusal

  @envelope_size 30
  @body_length 17
  @envelope_version 0x02
  @probe_reply_kind 0x0A
  @flag_mask 0b11

  @enforce_keys [
    :version,
    :kind,
    :epoch,
    :state_seq,
    :flags,
    :slot,
    :database_id,
    :nonce,
    :state,
    :applied_state_seq
  ]
  defstruct [
    :version,
    :kind,
    :epoch,
    :state_seq,
    :flags,
    :slot,
    :database_id,
    :nonce,
    :state,
    :applied_state_seq
  ]

  @type t :: %__MODULE__{
          version: byte(),
          kind: byte(),
          epoch: non_neg_integer(),
          state_seq: non_neg_integer(),
          flags: non_neg_integer(),
          slot: non_neg_integer(),
          database_id: non_neg_integer(),
          nonce: non_neg_integer(),
          state: byte(),
          applied_state_seq: non_neg_integer()
        }

  @doc "The length of the envelope that opens every node-to-node payload."
  @spec envelope_size() :: pos_integer()
  def envelope_size, do: @envelope_size

  @doc "The length of the body: the nonce, the member state byte, the applied state sequence."
  @spec body_length() :: pos_integer()
  def body_length, do: @body_length

  @doc "The envelope version byte every node-to-node payload carries."
  @spec envelope_version() :: byte()
  def envelope_version, do: @envelope_version

  @doc "The control kind of a probe reply."
  @spec probe_reply_kind() :: byte()
  def probe_reply_kind, do: @probe_reply_kind

  @doc """
  Reads a CLUSTER_PROBE_REPLY payload.

  The refusal names the rule the payload broke: the length, the envelope
  version, the control kind, the flag bits, or a control message that set a slot
  or a database id.
  """
  @spec decode(binary()) :: t()
  def decode(payload) when is_binary(payload) do
    total = @envelope_size + @body_length

    if byte_size(payload) != total do
      raise Refusal,
        message:
          "A cluster probe reply is #{total} bytes: the #{@envelope_size}-byte envelope and " <>
            "the #{@body_length}-byte body. This one is #{byte_size(payload)}. Fix: decode " <>
            "it as a control message, not as a frame body alone."
    end

    <<version, kind, epoch::unsigned-big-64, state_seq::unsigned-big-64, flags::unsigned-big-16,
      slot::unsigned-big-16, database_id::unsigned-big-64, nonce::unsigned-big-64, state,
      applied_state_seq::unsigned-big-64>> = payload

    reply = %__MODULE__{
      version: version,
      kind: kind,
      epoch: epoch,
      state_seq: state_seq,
      flags: flags,
      slot: slot,
      database_id: database_id,
      nonce: nonce,
      state: state,
      applied_state_seq: applied_state_seq
    }

    check(reply)
    reply
  end

  @doc "The payload's bytes, big-endian."
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{} = reply) do
    <<reply.version, reply.kind, reply.epoch::unsigned-big-64, reply.state_seq::unsigned-big-64,
      reply.flags::unsigned-big-16, reply.slot::unsigned-big-16,
      reply.database_id::unsigned-big-64, reply.nonce::unsigned-big-64, reply.state,
      reply.applied_state_seq::unsigned-big-64>>
  end

  defp check(%__MODULE__{version: version}) when version != @envelope_version do
    raise Refusal,
      message:
        "A cluster probe reply is envelope version #{@envelope_version} and this one is " <>
          "#{version}. Fix: run the same build on every node; nodes of different builds " <>
          "are never mixed."
  end

  defp check(%__MODULE__{kind: kind}) when kind != @probe_reply_kind do
    raise Refusal,
      message:
        "A cluster probe reply is control kind 0x#{Integer.to_string(@probe_reply_kind, 16)} " <>
          "and this one is 0x#{Integer.to_string(kind, 16)}. Fix: check the opcode before " <>
          "decoding the payload as a probe reply."
  end

  defp check(%__MODULE__{flags: flags}) do
    extra = Bitwise.band(flags, Bitwise.bnot(@flag_mask))
    extra = Bitwise.band(extra, 0xFFFF)

    if extra != 0 do
      raise Refusal,
        message:
          "A cluster probe reply sets flag bits 0x#{Integer.to_string(extra, 16)}, and only " <>
            "the ack-requested and last-of-chunk bits are defined. Fix: send zero, or the " <>
            "two defined bits."
    end
  end

  defp check(%__MODULE__{slot: slot, database_id: database_id})
       when slot != 0 or database_id != 0 do
    raise Refusal,
      message:
        "A control message is not slot or database scoped, yet slot #{slot} and database " <>
          "#{database_id} are set. Fix: send 0 for both on a cluster probe reply."
  end

  defp check(%__MODULE__{}), do: :ok
end
