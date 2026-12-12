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

defmodule Hoarddb.Wire.Keyed.Refusal do
  @moduledoc """
  A keyed request the codec will not write, and the fix in words.

  Every refusal names the member it is about, so a caller that put an update
  operator on an insert reads which member the wire has no bytes for rather than
  which byte failed.
  """

  defexception [:message]

  @type t :: %__MODULE__{message: String.t()}
end

defmodule Hoarddb.Wire.Keyed.FieldWrite do
  @moduledoc """
  One field entry of a write: the field's id and, per class, its operator, verb,
  value or verb argument.

  `value` is the field's value exactly as the wire carries it: a BSON type byte
  then the value's bytes, a rename's 2-byte target field id on operator 9, or `nil`
  for an unset. `argument` is a store verb's BSON document, or `nil` for a pop with
  no count.
  """

  defstruct id: nil, op: 0, verb: 0, value: nil, argument: nil

  @type t :: %__MODULE__{
          id: non_neg_integer() | nil,
          op: non_neg_integer(),
          verb: non_neg_integer(),
          value: binary() | nil,
          argument: binary() | nil
        }
end

defmodule Hoarddb.Wire.Keyed.GuardTerm do
  @moduledoc """
  One equality a guard requires of the stored document before the write applies:
  the guarded field's id and the value it must equal, as a type byte and its bytes.
  """

  defstruct id: nil, value: nil

  @type t :: %__MODULE__{id: non_neg_integer() | nil, value: binary() | nil}
end

defmodule Hoarddb.Wire.Keyed.Write do
  @moduledoc """
  One keyed write: the class byte, the 40-byte header's versions and id encoding,
  and the class's own form.

  `class` is one of `Hoarddb.Wire.Constants.write_classes/0`; `fields` carries the
  class form's field entries; `guard` and `return` are the trailer of an update and
  a delete; `count`, `lease` and `until` belong to the lease classes. `id_value` is
  the inserted document's id as a type byte and its bytes, on an insert and an
  upsert only.
  """

  defstruct class: nil,
            bucket_id: nil,
            decl_version: 0,
            schema_seen: 0,
            enc_id: <<>>,
            id_value: nil,
            fields: [],
            guard: [],
            return: 0,
            count: 0,
            lease: nil,
            until: 0

  @type t :: %__MODULE__{
          class: non_neg_integer() | nil,
          bucket_id: non_neg_integer() | nil,
          decl_version: integer(),
          schema_seen: integer(),
          enc_id: binary(),
          id_value: binary() | nil,
          fields: [FieldWrite.t()],
          guard: [GuardTerm.t()],
          return: non_neg_integer(),
          count: non_neg_integer(),
          lease: binary() | nil,
          until: integer()
        }
end

defmodule Hoarddb.Wire.Keyed.Request do
  @moduledoc """
  One RING_KEYED payload: the client prologue, then the write it carries.
  """

  defstruct [:prologue, :write]

  @type t :: %__MODULE__{
          prologue: Hoarddb.Wire.Prologue.t() | nil,
          write: Write.t() | nil
        }
end

defmodule Hoarddb.Wire.Keyed do
  @moduledoc """
  The RING_KEYED payload of a keyed write: the 20-byte client prologue, the class
  byte, the 40-byte header and the class's form.

  This module writes the nine write classes: insert (1), update (2), upsert (3),
  delete (4), the store verb (5) and the four lease classes -- claim (6), ack (7),
  release (8) and extend (9). A read class has a form of its own and is written by
  `Hoarddb.Wire.KeyedRead`.

  What the owner would refuse is refused here first, with the member named and the
  fix in words, so a malformed write never costs a round trip.
  """

  import Bitwise, only: [bsl: 2, bor: 2]

  alias Hoarddb.Bson.ProtocolError
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.Keyed.FieldWrite
  alias Hoarddb.Wire.Keyed.GuardTerm
  alias Hoarddb.Wire.Keyed.Refusal
  alias Hoarddb.Wire.Keyed.Request
  alias Hoarddb.Wire.Keyed.Write
  alias Hoarddb.Wire.Prologue
  alias Hoarddb.Wire.TypedValue

  @max_encoded_id Map.fetch!(Constants.limits(), "MaxEncodedID")
  @max_guard_terms Map.fetch!(Constants.limits(), "MaxGuardTerms")
  @max_verb_arg Map.fetch!(Constants.limits(), "MaxVerbArgBytes")
  @max_payload Map.fetch!(Constants.limits(), "MaxSubScanBody")
  @max_fields 0xFFFF

  @trailer Constants.trailer()
  @guard_bit Map.fetch!(@trailer, "guard_bit")
  @return_shift Map.fetch!(@trailer, "return_shift")
  @return_after @trailer |> Map.fetch!("return_modes") |> Map.fetch!("ReturnAfter")

  # prevEnd belongs to the ordering node: a client body always carries 0:0, the
  # sixteen zero bytes of the previous epoch's last position.
  @prev_end <<0::128>>

  # The update operator that removes a field and carries no value at all.
  @unset 2
  # The update operator whose value is the target field's 2-byte id.
  @rename_to 9

  @doc """
  The payload of `request`: the prologue, then the class byte, the header and the
  class form.

  Refuses a request that carries no write, a write of a class this encoder does not
  write, a member the class does not use, an id encoding of no bytes or past the
  cap, and every field entry the owner would refuse.
  """
  @spec encode(Request.t()) :: binary()
  def encode(%Request{prologue: nil}) do
    raise Refusal,
      message:
        "A keyed request opens with the 20-byte client prologue and this one carries " <>
          "none. Fix: set request.prologue to %Hoarddb.Wire.Prologue{}, whose epoch 0 " <>
          "asks the node to route the request."
  end

  def encode(%Request{prologue: %Prologue{}, write: nil}) do
    raise Refusal,
      message:
        "A keyed request carries one write and this one carries none. Fix: set " <>
          "request.write to the write class and its form."
  end

  def encode(%Request{prologue: %Prologue{} = prologue, write: %Write{} = write}) do
    payload = [Prologue.encode(prologue), body(write)]
    size = IO.iodata_length(payload)

    if size > @max_payload do
      raise Refusal,
        message:
          "The write would be #{size} bytes and a frame carries at most " <>
            "#{@max_payload}. Fix: write fewer fields, or store the large value as a " <>
            "blob and keep its id here."
    end

    IO.iodata_to_binary(payload)
  end

  @doc """
  The body of one write: the class byte, the 40-byte header and the class form,
  without the client prologue.

  A batch frames many of these behind one prologue and one count, so the body is
  written once here and reused.
  """
  @spec body(Write.t()) :: binary()
  def body(%Write{class: class} = write) do
    check_class!(write)
    check_id_value!(write)
    check_trailer!(write)
    check_lease_members!(write)

    IO.iodata_to_binary([<<class::8>>, header(write), form(write)])
  end

  defp check_class!(%Write{class: class}) when class in 1..9, do: :ok

  defp check_class!(%Write{class: class}) do
    raise Refusal,
      message:
        "Write class #{inspect(class)} is not a write class this encoder writes: 1 " <>
          "insert, 2 update, 3 upsert, 4 delete, 5 store verb, 6 claim, 7 ack, 8 " <>
          "release and 9 extend. Fix: set write.class to one of those, or write a " <>
          "read as a keyed read."
  end

  # Only a write that creates a document carries the document's own id as a typed
  # value: an update, a delete and a store verb name the document by its encoding.
  defp check_id_value!(%Write{class: class, id_value: nil}) when class in [1, 3] do
    raise Refusal,
      message:
        "Write class #{class} needs the id of the document and this one carries none. " <>
          "Fix: set write.id_value to the id's type byte and its bytes."
  end

  defp check_id_value!(%Write{class: class, id_value: value})
       when class not in [1, 3] and not is_nil(value) do
    raise Refusal,
      message:
        "Write class #{class} carries no id_value; only an insert (1) and an upsert " <>
          "(3) do, because the others name the document by its encoded id. Fix: drop " <>
          "write.id_value."
  end

  defp check_id_value!(%Write{}), do: :ok

  # A guard and a return mode belong to an update and a delete: they describe what
  # the write does to a document that may or may not be there.
  defp check_trailer!(%Write{class: class} = write) when class in [2, 4] do
    unless is_integer(write.return) and write.return in 0..2 do
      raise Refusal,
        message:
          "Return mode #{inspect(write.return)} is not one the wire carries: 0 none, " <>
            "1 the document after the write, 2 the document before it. Fix: set " <>
            "write.return to one of those."
    end

    :ok
  end

  defp check_trailer!(%Write{class: class, guard: guard, return: return}) do
    if guard != [] or return != 0 do
      raise Refusal,
        message:
          "Write class #{class} takes no guard and no return mode; both belong to an " <>
            "update (2) and a delete (4). Fix: drop write.guard and write.return, or " <>
            "write the change as an update."
    end

    :ok
  end

  # Count, lease and until belong to one lease class each: a claim counts the
  # messages it asks for, an ack, a release and an extend name the lease a claim
  # returned, and an extend alone moves its deadline. A member on a class that does
  # not use it has no bytes, so it is refused rather than dropped from the body
  # without a word.
  defp check_lease_members!(%Write{class: 6} = write) do
    if write.lease != nil or write.until != 0 do
      raise Refusal,
        message:
          "Write class 6 is a claim and a claim carries a count, not a lease id or a " <>
            "deadline. Fix: drop write.lease and write.until; the claim's reply " <>
            "returns the lease id to name in a later ack, release or extend."
    end

    :ok
  end

  defp check_lease_members!(%Write{class: class} = write) when class in [7, 8] do
    if write.count != 0 or write.until != 0 do
      raise Refusal,
        message:
          "Write class #{class} acts on a lease it names and carries no count or " <>
            "deadline. Fix: drop write.count and write.until; only a claim counts " <>
            "messages and only an extend moves a deadline."
    end

    :ok
  end

  defp check_lease_members!(%Write{class: 9} = write) do
    if write.count != 0 do
      raise Refusal,
        message:
          "Write class 9 extends a lease it names and carries no count. Fix: drop " <>
            "write.count; only a claim counts messages."
    end

    :ok
  end

  defp check_lease_members!(%Write{count: 0, lease: nil, until: 0}), do: :ok

  defp check_lease_members!(%Write{class: class}) do
    raise Refusal,
      message:
        "Write class #{class} takes no count, lease or until; those belong to the " <>
          "lease classes 6 to 9. Fix: drop write.count, write.lease and write.until, " <>
          "or write the request as a claim, an ack, a release or an extend."
  end

  defp header(%Write{} = write) do
    check_versions!(write)
    check_enc_id!(write)

    [
      <<write.bucket_id::unsigned-big-64, write.decl_version::unsigned-big-64,
        write.schema_seen::unsigned-big-64>>,
      @prev_end,
      write.enc_id
    ]
  end

  defp check_versions!(%Write{} = write) do
    unless is_integer(write.decl_version) and write.decl_version >= 0 and
             is_integer(write.schema_seen) and write.schema_seen >= 0 do
      raise Refusal,
        message:
          "The write carries a version before 0 (decl_version " <>
            "#{inspect(write.decl_version)}, schema_seen #{inspect(write.schema_seen)}), " <>
            "and versions count from 0. Fix: send the versions the declaration reply " <>
            "gave, or 0 before one has been read."
    end
  end

  defp check_enc_id!(%Write{enc_id: enc_id}) do
    size = byte_size(enc_id)

    if size == 0 or size > @max_encoded_id do
      raise Refusal,
        message:
          "The write carries an enc_id of #{size} bytes and the wire takes 1 to " <>
            "#{@max_encoded_id}. Fix: pass the id's EncodeComponent bytes, which are " <>
            "never empty."
    end
  end

  # An insert and an upsert: the id as a typed value, then the fields by id, each a
  # typed value.
  defp form(%Write{class: class} = write) when class in [1, 3] do
    check_field_count!(write)

    {entries, _seen} =
      map_fields(write, fn field, seen -> document_field!(field, class, seen) end)

    value = TypedValue.from_bytes(write.id_value)

    [
      <<byte_size(value.bytes)::unsigned-big-32>>,
      value.bytes,
      <<length(write.fields)::unsigned-big-16>>,
      entries
    ]
  end

  # An update: the fields by id, each an operator and the value the operator takes
  # (none for an unset, a 2-byte field id for a rename), then the trailer.
  defp form(%Write{class: 2} = write) do
    check_field_count!(write)
    {entries, _seen} = map_fields(write, &update_field!/2)
    [<<length(write.fields)::unsigned-big-16>>, entries, trailer(write)]
  end

  # A delete writes the id encoding and the trailer, and nothing else.
  defp form(%Write{class: 4} = write) do
    if write.fields != [] do
      raise Refusal,
        message:
          "Write class 4 is a delete and carries no fields; it names one document by " <>
            "its enc_id. Fix: drop write.fields, or write the change as an update (2)."
    end

    trailer(write)
  end

  # A store verb: one field id, the verb byte and the verb's BSON argument
  # document, which a pop may leave out.
  defp form(%Write{class: 5} = write) do
    if length(write.fields) != 1 do
      raise Refusal,
        message:
          "Write class 5 names exactly one store field and this one names " <>
            "#{length(write.fields)}. Fix: send one field entry: the store's id, its " <>
            "verb and the verb's argument."
    end

    field = hd(write.fields)
    check_field_id!(field)

    if field.op != 0 do
      raise Refusal,
        message:
          "Field #{field.id} carries update operator #{field.op} and a store verb takes " <>
            "a verb instead. Fix: drop the operator and set the field's verb."
    end

    verb = field.verb

    unless is_integer(verb) and verb in 1..7 do
      raise Refusal,
        message:
          "Field #{field.id} carries store verb #{inspect(verb)}; the wire takes 1 to 7: " <>
            "1 push, 2 pop, 3 take, 4 put, 5 inc, 6 push many and 7 put many. Fix: set " <>
            "the field's verb to one of those."
    end

    if field.value != nil do
      raise Refusal,
        message:
          "Field #{field.id} carries a value and a store verb carries its argument " <>
            "document instead, which opens with its length word and not with a type " <>
            "byte. Fix: set the field's argument in place of its value."
    end

    argument = field.argument || <<>>

    if byte_size(argument) > @max_verb_arg do
      raise Refusal,
        message:
          "The argument of field #{field.id} is #{byte_size(argument)} bytes and the " <>
            "wire takes at most #{@max_verb_arg}. Fix: push fewer elements in one call."
    end

    if argument != <<>>, do: check_argument!(field, argument)

    [
      <<field.id::unsigned-big-16>>,
      <<verb::8>>,
      <<byte_size(argument)::unsigned-big-32>>,
      argument
    ]
  end

  # A lease class names one store field and the lease on it: a claim asks for
  # elements, and an ack, a release and an extend name the lease a claim returned.
  # The clock the four carry and a claim's nonce are the ordering owner's to stamp,
  # so a client writes zeros there and a client request carries no clock at all.
  defp form(%Write{class: class} = write) when class in 6..9 do
    if length(write.fields) != 1 do
      raise Refusal,
        message:
          "Write class #{class} names exactly one store field and this one names " <>
            "#{length(write.fields)}. Fix: send one field entry: the store's id and, " <>
            "per class, the count or the lease id."
    end

    field = hd(write.fields)
    check_field_id!(field)

    if field.op != 0 or field.verb != 0 or field.value != nil or field.argument != nil do
      raise Refusal,
        message:
          "Field #{field.id} of write class #{class} carries an operator, a verb or " <>
            "a value, and a lease class names the field id alone. Fix: send the " <>
            "field's id and put the count or the lease on write."
    end

    lease_form(class, field, write)
  end

  # [field id:2][count:2][clock:8][nonce:16]; the clock and the nonce are the
  # ordering owner's to stamp, so a client writes eight and sixteen zero bytes.
  defp lease_form(6, field, write) do
    unless is_integer(write.count) and write.count in 0..0xFFFF do
      raise Refusal,
        message:
          "The claim asks for #{inspect(write.count)} messages and the wire counts " <>
            "them in 2 bytes, so 0 to 65535. Fix: set write.count to the number of " <>
            "messages to lease, 1 or more."
    end

    [<<field.id::unsigned-big-16>>, <<write.count::unsigned-big-16>>, <<0::64>>, <<0::128>>]
  end

  # [field id:2][lease:16][clock:8].
  defp lease_form(class, field, write) when class in [7, 8] do
    [
      <<field.id::unsigned-big-16>>,
      lease!(class, write.lease),
      <<0::64>>
    ]
  end

  # [field id:2][lease:16][clock:8][until:8].
  defp lease_form(9, field, write) do
    unless is_integer(write.until) and write.until >= 0 do
      raise Refusal,
        message:
          "The extend moves the lease to #{inspect(write.until)} ms and a deadline " <>
            "counts forward from the epoch. Fix: set write.until to a positive " <>
            "number of milliseconds."
    end

    [
      <<field.id::unsigned-big-16>>,
      lease!(9, write.lease),
      <<0::64>>,
      <<write.until::unsigned-big-64>>
    ]
  end

  defp lease!(_class, nil) do
    raise Refusal,
      message:
        "A lease class names the lease to act on and this one carries none. Fix: " <>
          "set write.lease to the 16 bytes the 'lease' member of a claim's reply " <>
          "returned."
  end

  defp lease!(_class, lease) when is_binary(lease) and byte_size(lease) == 16, do: lease

  defp lease!(class, lease) do
    size = if is_binary(lease), do: byte_size(lease), else: 0

    raise Refusal,
      message:
        "Write class #{class} names a lease of #{size} bytes and a lease id is 16. " <>
          "Fix: set write.lease to the 16 bytes the 'lease' member of a claim's " <>
          "reply returned."
  end

  defp document_field!(%FieldWrite{} = field, class, seen) do
    check_field_id!(field)

    if field.op != 0 do
      raise Refusal,
        message:
          "Field #{field.id} carries update operator #{field.op} and write class " <>
            "#{class} applies whole values, not operators. Fix: drop the operator, or " <>
            "write the change as an update (2)."
    end

    if field.verb != 0 do
      raise Refusal,
        message:
          "Field #{field.id} carries store verb #{field.verb} and write class #{class} " <>
            "carries none. Fix: drop the verb, or write the verb as a store-verb " <>
            "write (5)."
    end

    if field.argument != nil do
      raise Refusal,
        message:
          "Field #{field.id} carries a store verb's argument and write class #{class} " <>
            "writes a value. Fix: set the field's value, or write the verb as a " <>
            "store-verb write (5)."
    end

    value = check_value!(field)
    check_one_entry_per_field!(seen, field)

    [
      <<field.id::unsigned-big-16>>,
      <<byte_size(value.bytes)::unsigned-big-32>>,
      value.bytes
    ]
  end

  defp update_field!(%FieldWrite{} = field, seen) do
    check_field_id!(field)

    if field.verb != 0 do
      raise Refusal,
        message:
          "Field #{field.id} carries store verb #{field.verb} and write class 2 carries " <>
            "none. Fix: drop the verb, or write the verb as a store-verb write (5)."
    end

    if field.argument != nil do
      raise Refusal,
        message:
          "Field #{field.id} carries a store verb's argument and write class 2 writes " <>
            "a value. Fix: set the field's value, or write the verb as a store-verb " <>
            "write (5)."
    end

    op = field.op

    unless is_integer(op) and op in 1..9 do
      raise Refusal,
        message:
          "Field #{field.id} carries update operator #{inspect(op)} and an update takes " <>
            "1 to 9: 1 set, 2 unset, 3 inc, 4 mul, 5 push, 6 add to set, 7 min, 8 max, " <>
            "9 rename to. Fix: set the field's op to one of those."
    end

    value = update_value!(field, op)
    check_one_entry_per_field!(seen, field)

    [
      <<op::8>>,
      <<field.id::unsigned-big-16>>,
      <<byte_size(value)::unsigned-big-32>>,
      value
    ]
  end

  defp update_value!(%FieldWrite{value: nil}, @unset), do: <<>>

  defp update_value!(%FieldWrite{} = field, @unset) do
    raise Refusal,
      message:
        "Field #{field.id} carries update operator 2 (unset) and a value, and an unset " <>
          "writes no value. Fix: drop the field's value, or use set (1) to write one."
  end

  defp update_value!(%FieldWrite{} = field, @rename_to) do
    size = if is_binary(field.value), do: byte_size(field.value), else: 0

    if size != 2 do
      raise Refusal,
        message:
          "Field #{field.id} renames to a field id and the wire carries it in 2 bytes; " <>
            "#{size} were given. Fix: set the field's value to a 2-byte big-endian " <>
            "field id, such as <<0, 2>> for field 2."
    end

    field.value
  end

  defp update_value!(%FieldWrite{} = field, _op), do: check_value!(field).bytes

  # The trailer every update and delete ends with: bit 0 says a guard follows, bits
  # 1 and 2 hold the return mode, and no other bit is written. The guard is the
  # equalities the stored document must still satisfy, by field id ascending, so the
  # write applies to the document the caller read and not to one another writer
  # replaced.
  defp trailer(%Write{} = write) do
    guard = write.guard
    count = length(guard)

    if count > @max_guard_terms do
      raise Refusal,
        message:
          "The guard names #{count} terms and the wire takes at most " <>
            "#{@max_guard_terms}. Fix: guard on the fields that decide the write, not " <>
            "on every field of the document."
    end

    if write.class == 4 and write.return == @return_after do
      raise Refusal,
        message:
          "A delete cannot return the document after it is gone: write class 4 with " <>
            "return mode #{@return_after} names a document that no longer exists. " <>
            "Fix: set write.return to 2 for the document as it was, or 0 for the " <>
            "acknowledgement alone."
    end

    byte = bor(bsl(write.return, @return_shift), if(guard == [], do: 0, else: @guard_bit))

    if guard == [] do
      <<byte::8>>
    else
      {terms, _previous} = Enum.map_reduce(guard, 0, &guard_term!/2)
      [<<byte::8>>, <<count::8>>, terms]
    end
  end

  defp guard_term!(%GuardTerm{} = term, previous) do
    unless is_integer(term.id) and term.id >= 2 do
      raise Refusal,
        message:
          "The guard names field id #{inspect(term.id)} and ids 0 and 1 are reserved. " <>
            "Fix: guard on a declared field, whose id starts at 2."
    end

    if term.id <= previous do
      raise Refusal,
        message:
          "The guard names field id #{term.id} after field id #{previous}. Fix: order " <>
            "the guard terms by ascending field id with no repeats."
    end

    if term.value == nil do
      raise Refusal,
        message:
          "The guard term for field #{term.id} has no value. Fix: set the term's value " <>
            "to the value the stored field must equal, as a type byte and its bytes."
    end

    value = TypedValue.from_bytes(term.value)

    {[
       <<term.id::unsigned-big-16>>,
       <<byte_size(value.bytes)::unsigned-big-32>>,
       value.bytes
     ], term.id}
  end

  defp check_argument!(%FieldWrite{} = field, argument) do
    try do
      Reader.read(argument)
    rescue
      error in ProtocolError ->
        raise Refusal,
          message:
            "The argument of store verb #{field.verb} on field #{field.id} is not one " <>
              "BSON document: #{Exception.message(error)} Fix: build it with " <>
              "Hoarddb.Bson.Writer, or leave the field's argument nil for a pop with " <>
              "no count."
    end
  end

  defp check_value!(%FieldWrite{value: nil} = field) do
    raise Refusal,
      message:
        "Field #{field.id} carries no value. Fix: set the field's value to the value " <>
          "the class takes, as a type byte and its bytes."
  end

  defp check_value!(%FieldWrite{} = field), do: TypedValue.from_bytes(field.value)

  defp check_field_count!(%Write{} = write) do
    count = length(write.fields)

    if count > @max_fields do
      raise Refusal,
        message:
          "Write class #{write.class} carries #{count} fields and the wire counts them " <>
            "in 2 bytes, so at most #{@max_fields}. Fix: write the document in fewer " <>
            "fields."
    end
  end

  defp check_field_id!(%FieldWrite{id: id}) do
    unless is_integer(id) and id in 1..@max_fields do
      raise Refusal,
        message:
          "Field id #{inspect(id)} is outside 1 to #{@max_fields}; id 0 is never " <>
            "allocated. Fix: send the field's id from the bucket's declaration."
    end
  end

  defp check_one_entry_per_field!(seen, %FieldWrite{} = field) do
    if MapSet.member?(seen, field.id) do
      raise Refusal,
        message:
          "Field id #{field.id} appears twice. Fix: an operation carries one entry per " <>
            "field id, so combine the two into one."
    end
  end

  defp map_fields(%Write{fields: fields}, fun) do
    Enum.map_reduce(fields, MapSet.new(), fn field, seen ->
      {fun.(field, seen), MapSet.put(seen, field.id)}
    end)
  end
end
