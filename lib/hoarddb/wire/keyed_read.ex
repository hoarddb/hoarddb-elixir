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

defmodule Hoarddb.Wire.KeyedRead.Nearest do
  @moduledoc """
  The query of a nearest read: the metric, how many elements, and the vector to
  compare.
  """

  defstruct metric: 0, k: 0, field: "", vector: <<>>

  @type t :: %__MODULE__{
          metric: non_neg_integer(),
          k: non_neg_integer(),
          field: String.t(),
          vector: binary()
        }
end

defmodule Hoarddb.Wire.KeyedRead.Aggregate do
  @moduledoc """
  One aggregate read: which maintained aggregate to run, or describe them all.
  """

  defstruct kind: 0, field: "", by: ""

  @type t :: %__MODULE__{kind: non_neg_integer(), field: String.t(), by: String.t()}
end

defmodule Hoarddb.Wire.KeyedRead.Options do
  @moduledoc """
  What a read carries after its class form: a local answer and the expansions to
  read.
  """

  defstruct local: false, expand: nil

  @type t :: %__MODULE__{local: boolean(), expand: [Hoarddb.Wire.Canonical.Expand.t()] | nil}
end

defmodule Hoarddb.Wire.KeyedRead.Read do
  @moduledoc """
  One keyed read: the class byte, the 40-byte header's versions and id encoding,
  and the class's own form.
  """

  defstruct class: nil,
            bucket_id: nil,
            decl_version: 0,
            schema_seen: 0,
            enc_id: <<>>,
            field_id: 0,
            limit: 0,
            after: nil,
            lease: nil,
            key: nil,
            fields: nil,
            nearest: nil,
            aggregate: nil,
            options: %Hoarddb.Wire.KeyedRead.Options{}

  @type t :: %__MODULE__{
          class: non_neg_integer() | nil,
          bucket_id: non_neg_integer() | nil,
          decl_version: integer(),
          schema_seen: integer(),
          enc_id: binary(),
          field_id: non_neg_integer(),
          limit: non_neg_integer(),
          after: binary() | nil,
          lease: binary() | nil,
          key: String.t() | nil,
          fields: [String.t()] | nil,
          nearest: Hoarddb.Wire.KeyedRead.Nearest.t() | nil,
          aggregate: Hoarddb.Wire.KeyedRead.Aggregate.t() | nil,
          options: Hoarddb.Wire.KeyedRead.Options.t()
        }
end

defmodule Hoarddb.Wire.KeyedRead.Request do
  @moduledoc """
  One RING_KEYED payload: the client prologue, then the read it carries.
  """

  defstruct [:prologue, :read]

  @type t :: %__MODULE__{
          prologue: Hoarddb.Wire.Prologue.t() | nil,
          read: Hoarddb.Wire.KeyedRead.Read.t() | nil
        }
end

defmodule Hoarddb.Wire.KeyedRead do
  @moduledoc """
  The RING_KEYED payload of a keyed read: the 20-byte client prologue, the class
  byte, the 40-byte header and the class's form.

  The nine read classes are:

      get         0x81  enc_id, then the options trailer
      peek        0x82  enc_id, field id, count
      store list  0x83  enc_id, field id, limit, cursor
      store count 0x84  enc_id, field id
      lease_get   0x87  enc_id, field id, the 16-byte lease
      store_get   0x88  enc_id, field id, key
      get_fields  0x89  enc_id, the field names, then the options trailer
      nearest     0x8A  enc_id, field id, metric, k, name, vector
      aggregate   0x8B  enc_id, field id, kind, field, by, limit, cursor

  A member a class does not use has no bytes, so it is refused rather than dropped
  from the body without a word; a member the class needs but the caller left out is
  refused here instead of reaching the owner as a zero. The refusals name the
  member and the fix, so a malformed read never costs a round trip.
  """

  import Bitwise, only: [band: 2, bsr: 2]

  alias Hoarddb.Bson.Document
  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Canonical.Expand
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.Keyed.Refusal
  alias Hoarddb.Wire.KeyedRead.Aggregate
  alias Hoarddb.Wire.KeyedRead.Nearest
  alias Hoarddb.Wire.KeyedRead.Options
  alias Hoarddb.Wire.KeyedRead.Read
  alias Hoarddb.Wire.KeyedRead.Request
  alias Hoarddb.Wire.Intents
  alias Hoarddb.Wire.Prologue

  @limits Constants.limits()
  @max_encoded_id Map.fetch!(@limits, "MaxEncodedID")
  @max_after Map.fetch!(@limits, "MaxAfter")
  @max_peek Map.fetch!(@limits, "MaxPeek")
  @max_fields Map.fetch!(@limits, "MaxFields")
  @max_name Map.fetch!(@limits, "MaxName")
  @max_verb_key Map.fetch!(@limits, "MaxVerbKeyBytes")
  @max_expand Map.fetch!(@limits, "MaxExpandFields")
  @max_nearest_name Map.fetch!(@limits, "MaxNearestName")
  @max_nearest_vector Map.fetch!(@limits, "MaxNearestVector")
  @aggregate_max_limit Map.fetch!(@limits, "AggregateMaxLimit")
  @max_options_trailer Map.fetch!(@limits, "MaxOptionsTrailer")
  @max_payload Map.fetch!(@limits, "MaxSubScanBody")

  @read_classes Constants.read_classes() |> Map.values() |> Enum.sort()

  # The most elements one store list page returns. ring-constants.json does not
  # publish it (the wire keeps the page cap private), so the driver states it where
  # the limit is enforced.
  @max_store_page 1000

  # The longest a field name or an aggregate path can be: the wire carries its
  # length in one byte.
  @max_path 255

  # The classes that carry the options trailer; the other read classes take none.
  @carries_options [129, 131, 137]

  @doc """
  The payload of `request`: the prologue, then the class byte, the header and the
  class form.

  Refuses a request that carries no read, a class this encoder does not read, a
  member the class does not use, an id encoding of no bytes or past the cap, and
  every limit, cursor, key, lease, vector and aggregate the owner would refuse.
  """
  @spec encode(Request.t()) :: binary()
  def encode(%Request{prologue: nil}) do
    raise Refusal,
      message:
        "A keyed request opens with the 20-byte client prologue and this one carries " <>
          "none. Fix: set request.prologue to %Hoarddb.Wire.Prologue{}, whose epoch 0 " <>
          "asks the node to route the request."
  end

  def encode(%Request{prologue: %Prologue{}, read: nil}) do
    raise Refusal,
      message:
        "A keyed request carries one read and this one carries none. Fix: set " <>
          "request.read to the read class and its form."
  end

  def encode(%Request{prologue: %Prologue{} = prologue, read: %Read{} = read}) do
    payload = [Prologue.encode(prologue), body(read)]
    size = IO.iodata_length(payload)

    if size > @max_payload do
      raise Refusal,
        message:
          "The read would be #{size} bytes and a frame carries at most #{@max_payload}. " <>
            "Fix: ask for fewer field names or expansions."
    end

    IO.iodata_to_binary(payload)
  end

  @doc """
  The body of one read: the class byte, the 40-byte header and the class form,
  without the client prologue.

  A get-many frame carries many of these behind one prologue and one count, so the
  body is written once here and reused.
  """
  @spec body(Read.t()) :: binary()
  def body(%Read{} = read) do
    Intents.check_read(read)
    check_class!(read)
    check_form!(read)

    IO.iodata_to_binary([
      <<read.class::8>>,
      header(read),
      form(read),
      options_trailer!(read)
    ])
  end

  defp check_class!(%Read{class: class}) when class in @read_classes, do: :ok

  defp check_class!(%Read{class: class}) do
    raise Refusal,
      message:
        "Read class #{inspect(class)} is not a read class the wire carries: 129 get, " <>
          "130 peek, 131 store list, 132 store count, 135 lease_get, 136 store_get, " <>
          "137 get_fields, 138 nearest and 139 aggregate. Fix: set read.class to one " <>
          "of those, or write a change as a keyed write."
  end

  # The header every class carries: the bucket id, the versions the client holds,
  # the 16 zero bytes a client writes for prevEnd, and the document id's encoding.
  defp header(%Read{} = read) do
    check_bucket!(read.bucket_id)

    unless is_integer(read.decl_version) and read.decl_version >= 0 and
             is_integer(read.schema_seen) and read.schema_seen >= 0 do
      raise Refusal,
        message:
          "Read class #{read.class} carries decl_version " <>
            "#{inspect(read.decl_version)} and schema_seen #{inspect(read.schema_seen)}, " <>
            "and versions count from 0. Fix: send the versions the declaration reply " <>
            "gave, or 0 before one has been read."
    end

    size = if is_binary(read.enc_id), do: byte_size(read.enc_id), else: 0

    if size == 0 or size > @max_encoded_id do
      raise Refusal,
        message:
          "Read class #{read.class} carries an enc_id of #{size} bytes and the wire " <>
            "takes 1 to #{@max_encoded_id}. Fix: pass the id's EncodeComponent bytes, " <>
            "which are never empty."
    end

    <<read.bucket_id::unsigned-big-64, read.decl_version::unsigned-big-64,
      read.schema_seen::unsigned-big-64, 0::128, read.enc_id::binary>>
  end

  defp check_bucket!(bucket_id) do
    unless is_integer(bucket_id) and bucket_id >= 0 and bucket_id <= 0xFFFFFFFFFFFFFFFF do
      raise Refusal,
        message:
          "The read carries bucket_id #{inspect(bucket_id)} and the wire takes an " <>
            "unsigned 64-bit id. Fix: send the id the routing table resolved."
    end
  end

  # Which members a class uses, and what it refuses. A member a class does not use
  # has no bytes, so it is refused rather than dropped from the body without a word;
  # a member the class needs but the caller left out is refused here instead of
  # reaching the owner as a zero.
  defp check_form!(%Read{} = read) do
    uses_fields = read.class == 137
    uses_field = read.class not in [129, 137]
    uses_limit = read.class in [130, 131, 139]
    uses_after = read.class in [131, 139]
    uses_lease = read.class == 135
    uses_key = read.class == 136

    check_field_names_member!(read, uses_fields)
    check_lease_member!(read, uses_lease)
    check_field_member!(read, uses_field)
    check_key_member!(read, uses_key)
    check_limit_member!(read, uses_limit)
    check_after_member!(read, uses_after)
    check_nearest!(read)
    check_aggregate!(read)
    check_options_member!(read)
    check_options!(read.options)
  end

  defp check_field_names_member!(%Read{fields: fields} = read, true) do
    check_field_names!(fields)

    if read.field_id != 0 do
      raise Refusal,
        message:
          "A get_fields names scalar fields in read.fields and no store field, and " <>
            "this one names field id #{read.field_id}. Fix: drop read.field_id, or " <>
            "read the store field with a store list."
    end
  end

  defp check_field_names_member!(%Read{fields: nil}, false), do: :ok

  defp check_field_names_member!(%Read{class: class, fields: fields}, false) do
    raise Refusal,
      message:
        "Read class #{class} returns no scalar field names and this one names " <>
          "#{length(fields)}. Fix: drop read.fields; only a get_fields (137) carries " <>
          "them."
  end

  defp check_field_member!(%Read{class: class, field_id: field_id}, uses_field) do
    cond do
      uses_field and (not is_integer(field_id) or field_id < 1) ->
        raise Refusal,
          message:
            "Read class #{class} names a store field and field id #{inspect(field_id)} " <>
              "is not allocated. Fix: send the field's id from 1, as the bucket's " <>
              "declaration lists it."

      not uses_field and field_id != 0 ->
        raise Refusal,
          message:
            "Read class #{class} names no store field and this one names field id " <>
              "#{field_id}. Fix: drop read.field_id."

      true ->
        :ok
    end
  end

  defp check_lease_member!(%Read{lease: lease}, true), do: check_lease!(lease)

  defp check_lease_member!(%Read{lease: nil}, false), do: :ok

  defp check_lease_member!(%Read{class: class, lease: lease}, false) do
    raise Refusal,
      message:
        "Read class #{class} names no lease and this one carries #{inspect(lease)}. " <>
          "Fix: drop read.lease; only a lease_get (135) carries it."
  end

  defp check_key_member!(%Read{key: key}, true) do
    check_text!(
      key,
      "The store_get key",
      @max_verb_key,
      "set read.key to the element key or entry id"
    )
  end

  defp check_key_member!(%Read{key: key}, false) when key in [nil, ""], do: :ok

  defp check_key_member!(%Read{class: class, key: key}, false) do
    raise Refusal,
      message:
        "Read class #{class} names no element key and this one is #{inspect(key)}. " <>
          "Fix: drop read.key; only a store_get (136) carries one."
  end

  defp check_limit_member!(%Read{class: 130, limit: limit}, true) do
    unless is_integer(limit) and limit in 1..@max_peek do
      raise Refusal,
        message:
          "A peek asks for #{inspect(limit)} elements and the wire takes 1 to " <>
            "#{@max_peek}. Fix: set read.limit inside that range."
    end

    :ok
  end

  defp check_limit_member!(%Read{class: 131, limit: limit}, true) do
    unless is_integer(limit) and limit in 1..@max_store_page do
      raise Refusal,
        message:
          "A store list asks for #{inspect(limit)} elements and the wire takes 1 to " <>
            "#{@max_store_page}. Fix: set read.limit inside that range."
    end

    :ok
  end

  defp check_limit_member!(%Read{class: 139, limit: limit}, true) do
    unless is_integer(limit) and limit in 0..@aggregate_max_limit do
      raise Refusal,
        message:
          "An aggregate read asks for limit #{inspect(limit)} and it must be 0 (the " <>
            "default 100) to #{@aggregate_max_limit}. Fix: set read.limit inside that " <>
            "range."
    end

    :ok
  end

  defp check_limit_member!(%Read{limit: 0}, false), do: :ok

  defp check_limit_member!(%Read{class: class, limit: limit}, false) do
    raise Refusal,
      message:
        "Read class #{class} asks for no page and this one asks for #{inspect(limit)}. " <>
          "Fix: drop read.limit; only a peek (130), a store list (131) and an " <>
          "aggregate (139) page."
  end

  defp check_after_member!(%Read{after: after_bytes}, true) do
    size = if is_binary(after_bytes), do: byte_size(after_bytes), else: 0

    if size > @max_after do
      raise Refusal,
        message:
          "The cursor is #{size} bytes and the wire takes at most #{@max_after}. " <>
            "Fix: pass the cursor a previous page's reply returned, unchanged."
    end

    :ok
  end

  defp check_after_member!(%Read{after: after_bytes}, false) do
    size = if is_binary(after_bytes), do: byte_size(after_bytes), else: 0

    if size > 0 do
      raise Refusal,
        message:
          "Read class pages nothing and this one carries a cursor of #{size} bytes. " <>
            "Fix: drop read.after; only a store list (131) and an aggregate (139) page."
    end

    :ok
  end

  # A lease_get names the lease to read and this one names none, a shorter or longer
  # id, or the sixteen zero bytes a claim returns when the field had nothing.
  defp check_lease!(nil) do
    raise Refusal,
      message:
        "A lease_get names the lease to read and this one names none. Fix: set " <>
          "read.lease to the 16 bytes the 'lease' member of a claim's reply returned, " <>
          "then claim first if the field had nothing to lease."
  end

  defp check_lease!(lease) do
    size = if is_binary(lease), do: byte_size(lease), else: 0

    cond do
      size != 16 ->
        raise Refusal,
          message:
            "The lease id is #{size} bytes and a lease id is 16. Fix: set read.lease " <>
              "to the 16 bytes the 'lease' member of a claim's reply returned."

      zero_bytes?(lease) ->
        raise Refusal,
          message:
            "The lease id is sixteen zero bytes, which is what a claim returns when " <>
              "the field had nothing to lease. Fix: claim first and send the 'lease' " <>
              "member of its reply; with nothing to lease there is nothing to read."

      true ->
        :ok
    end
  end

  defp zero_bytes?(bytes) do
    Enum.all?(:binary.bin_to_list(bytes), &(&1 == 0))
  end

  defp check_field_names!(nil) do
    raise Refusal,
      message:
        "read.fields is empty. Send at least one field name such as [\"Name\"], or " <>
          "leave read.fields out to get every field."
  end

  defp check_field_names!([]), do: check_field_names!(nil)

  defp check_field_names!(names) when is_list(names) and names != [] do
    if length(names) > @max_fields do
      raise Refusal,
        message:
          "A get_fields names #{length(names)} fields and the wire takes at most " <>
            "#{@max_fields}. Fix: name the fields the caller reads, or read the whole " <>
            "document with a get."
    end

    Enum.reduce(names, MapSet.new(), fn name, seen ->
      check_text!(name, "A get_fields name", @max_path, "send each field name once")

      if MapSet.member?(seen, name) do
        raise Refusal,
          message: "A get_fields names #{inspect(name)} twice. Fix: send each field name once."
      end

      MapSet.put(seen, name)
    end)

    :ok
  end

  # A nearest's query is present exactly on a nearest class, and each of its
  # members sits inside its bound: a metric 1 to 3, k 1 to 100, a field name of 1 to
  # 255 bytes, and 4 to 16384 bytes of whole little-endian float32 values that are
  # finite.
  defp check_nearest!(%Read{class: class, nearest: nearest}) when class != 138 do
    if nearest != nil do
      raise Refusal,
        message:
          "Read class #{class} names no nearest query and this one carries one. Fix: " <>
            "drop read.nearest; only a nearest (138) carries it."
    end

    :ok
  end

  defp check_nearest!(%Read{class: 138, nearest: nil}) do
    raise Refusal,
      message:
        "A nearest names a query and this one carries none. Fix: set read.nearest to " <>
          "the metric, k, vector field name and vector."
  end

  defp check_nearest!(%Read{class: 138, nearest: %Nearest{} = nearest}) do
    unless is_integer(nearest.metric) and nearest.metric in 1..3 do
      raise Refusal,
        message:
          "The nearest metric is #{inspect(nearest.metric)} and the wire takes 1 " <>
            "cosine, 2 dot and 3 l2. Fix: set nearest.metric to one of the three."
    end

    unless is_integer(nearest.k) and nearest.k in 1..@max_peek do
      raise Refusal,
        message:
          "The nearest asks for k #{inspect(nearest.k)} and the wire takes 1 to " <>
            "#{@max_peek}. Fix: set nearest.k inside that range."
    end

    check_text!(
      nearest.field,
      "The nearest's vector field",
      @max_nearest_name,
      "set nearest.field to the element field that holds the vector"
    )

    vector = nearest.vector
    size = if is_binary(vector), do: byte_size(vector), else: 0

    if size < 4 or size > @max_nearest_vector or rem(size, 4) != 0 do
      raise Refusal,
        message:
          "The nearest vector is #{size} bytes and the wire takes 4 to " <>
            "#{@max_nearest_vector}, a multiple of 4 (little-endian float32 values). " <>
            "Fix: send one float32 per element of the stored vector."
    end

    unless finite_floats?(vector) do
      raise Refusal,
        message:
          "The nearest vector holds a NaN or an infinite value. Fix: send finite " <>
            "float32 values, or drop the element from the query."
    end

    :ok
  end

  # An aggregate read names its kind and only the paths that kind takes: a describe
  # takes none, a sum a field, a sum by a field and a by, and a count by a by.
  defp check_aggregate!(%Read{class: class, aggregate: aggregate}) when class != 139 do
    if aggregate != nil do
      raise Refusal,
        message:
          "Read class #{class} names no aggregate and this one carries one. Fix: " <>
            "drop read.aggregate; only an aggregate read (139) carries it."
    end

    :ok
  end

  defp check_aggregate!(%Read{class: 139, aggregate: nil}) do
    raise Refusal,
      message:
        "An aggregate read names a kind and this one carries none. Fix: set " <>
          "read.aggregate.kind to 0 describe, 1 sum, 2 sum by or 3 count by."
  end

  defp check_aggregate!(%Read{class: 139, aggregate: %Aggregate{} = aggregate}) do
    unless is_integer(aggregate.kind) and aggregate.kind in 0..3 do
      raise Refusal,
        message:
          "The aggregate kind is #{inspect(aggregate.kind)} and the wire takes 0 " <>
            "describe, 1 sum, 2 sum by and 3 count by. Fix: set aggregate.kind to one " <>
            "of the four."
    end

    field = aggregate.field || ""
    by = aggregate.by || ""

    check_path!(field, "The aggregate field", "set aggregate.field to the numeric field to sum")
    check_path!(by, "The aggregate by", "set aggregate.by to the field to group by")

    kind_takes_field = aggregate.kind in [1, 2]
    kind_takes_by = aggregate.kind in [2, 3]

    cond do
      kind_takes_field and field == "" ->
        raise Refusal,
          message:
            "Kind #{aggregate.kind} sums an element field and this one names none. " <>
              "Fix: set aggregate.field to the numeric field to sum."

      kind_takes_by and by == "" ->
        raise Refusal,
          message:
            "Kind #{aggregate.kind} groups by an element field and this one names " <>
              "none. Fix: set aggregate.by to the field to group by."

      not kind_takes_field and field != "" ->
        raise Refusal,
          message:
            "Kind #{aggregate.kind} takes no field to sum and this one names " <>
              "#{inspect(field)}. Fix: drop aggregate.field, or ask for a sum or a sum " <>
              "by."

      not kind_takes_by and by != "" ->
        raise Refusal,
          message:
            "Kind #{aggregate.kind} takes no by and this one names #{inspect(by)}. " <>
              "Fix: drop aggregate.by, or ask for a sum by or a count by."

      true ->
        :ok
    end
  end

  defp check_path!(path, what, fix) do
    unless String.valid?(path) do
      raise Refusal, message: "#{what} is not valid UTF-8 text. Fix: #{fix}."
    end

    size = byte_size(path)

    if size > @max_path do
      raise Refusal,
        message:
          "#{what} is #{size} bytes and the wire takes at most #{@max_path}. Fix: " <>
            "#{fix}, not a path through nested documents."
    end

    :ok
  end

  defp check_options_member!(%Read{class: class, options: options}) do
    if class not in @carries_options and not empty_options?(options) do
      raise Refusal,
        message:
          "Read class #{class} takes no options and this one names local or an " <>
            "expansion. Fix: drop read.options; only a get (129), a store list (131) " <>
            "and a get_fields (137) carry them."
    end

    :ok
  end

  # The options of a get, a store list and a get_fields: at most eight expansions, a
  # database only with its bucket, and one BSON document of equalities as a where.
  defp check_options!(nil), do: :ok

  defp check_options!(%Options{expand: nil}), do: :ok

  defp check_options!(%Options{expand: expansions}) when is_list(expansions) do
    if length(expansions) > @max_expand do
      raise Refusal,
        message:
          "The read asks for #{length(expansions)} expansions and one read takes at " <>
            "most #{@max_expand}. Fix: name the expansions this call reads, or read " <>
            "the far bucket in a second call."
    end

    expansions
    |> Enum.with_index()
    |> Enum.each(fn {expansion, index} -> check_expansion!(expansion, index) end)

    :ok
  end

  defp check_expansion!(%Expand{} = expansion, index) do
    cond do
      expansion.database not in [nil, ""] and expansion.bucket in [nil, ""] ->
        raise Refusal,
          message:
            "expand[#{index}] names database #{inspect(expansion.database)} and no " <>
              "bucket. Fix: name the bucket with it, or leave both empty and expand " <>
              "the field the declaration names as a reference."

      is_binary(expansion.database) and byte_size(expansion.database) > @max_name ->
        raise Refusal,
          message:
            "expand[#{index}] names a database longer than #{@max_name} bytes. Fix: " <>
              "name the database and bucket as the node lists them."

      is_binary(expansion.bucket) and byte_size(expansion.bucket) > @max_name ->
        raise Refusal,
          message:
            "expand[#{index}] names a bucket longer than #{@max_name} bytes. Fix: " <>
              "name the database and bucket as the node lists them."

      expansion.field not in [nil, ""] ->
        check_text!(
          expansion.field,
          "The expansion's field",
          @max_name,
          "name the scalar field whose value is the far id"
        )

      true ->
        :ok
    end

    if expansion.fields == [] do
      raise Refusal,
        message:
          "expand[#{index}].fields is empty, and an empty list has no encoding: it " <>
            "would arrive as every scalar field. Fix: leave fields out for every " <>
            "field, or name the ones you want."
    end

    if is_list(expansion.fields), do: check_field_names!(expansion.fields)

    if expansion.where != nil and not match?(%Document{}, expansion.where) do
      raise Refusal,
        message:
          "expand[#{index}].where is #{inspect(expansion.where)} and it must be one " <>
            "BSON document of equalities. Fix: build it with Hoarddb.Bson.Document."
    end

    :ok
  end

  # A name or a key on the wire is UTF-8 text of 1 to max_bytes bytes. A length
  # prefix counts bytes, so the check is on the encoding, not on the characters.
  defp check_text!(nil, what, max_bytes, fix) do
    raise Refusal,
      message: "#{what} is empty and the wire writes 1 to #{max_bytes} bytes there. Fix: #{fix}."
  end

  defp check_text!("", what, max_bytes, fix) do
    raise Refusal,
      message: "#{what} is empty and the wire writes 1 to #{max_bytes} bytes there. Fix: #{fix}."
  end

  defp check_text!(text, what, max_bytes, fix) when is_binary(text) do
    unless String.valid?(text) do
      raise Refusal,
        message:
          "#{what} is not valid UTF-8 text. Fix: #{fix}; encode a binary value as hex " <>
            "or base64 first."
    end

    size = byte_size(text)

    if size > max_bytes do
      raise Refusal,
        message: "#{what} is #{size} bytes and the wire takes at most #{max_bytes}. Fix: #{fix}."
    end

    :ok
  end

  # A float32 is finite when its eight exponent bits are not all ones: that pattern
  # is NaN or an infinity, and the owner compares numbers, not bit patterns.
  defp finite_floats?(vector) do
    Enum.all?(for <<bits::unsigned-little-32 <- vector>>, do: band(bsr(bits, 23), 0xFF) != 0xFF)
  end

  # The trailer of a get, a store list and a get_fields: nothing when the options
  # name nothing, and otherwise a 2-byte length and the ringOptionsDoc document.
  defp options_trailer!(%Read{class: class, options: options}) do
    if class in @carries_options and not empty_options?(options) do
      document = options_document!(options)
      size = byte_size(document)

      if 2 + size > @max_options_trailer do
        raise Refusal,
          message:
            "The read options trailer is #{2 + size} bytes and at most " <>
              "#{@max_options_trailer} are taken. Fix: drop local and expand, or ask " <>
              "for fewer fields of each expansion."
      end

      <<size::unsigned-big-16, document::binary>>
    else
      <<>>
    end
  end

  defp options_document!(%Options{} = options) do
    members =
      %{}
      |> put_local(options.local)
      |> put_expand(options.expand)

    Canonical.write("ringOptionsDoc", members)
  end

  defp put_local(members, true), do: Map.put(members, "local", true)
  defp put_local(members, _local), do: members

  defp put_expand(members, nil), do: members
  defp put_expand(members, []), do: members

  defp put_expand(members, expansions) do
    Map.put(members, "expand", Enum.map(expansions, &expand_member!/1))
  end

  defp expand_member!(%Expand{} = expansion) do
    %{
      "field" => presence(expansion.field),
      "database" => presence(expansion.database),
      "bucket" => presence(expansion.bucket),
      "fields" => expansion.fields,
      "where" => expansion.where
    }
  end

  defp empty_options?(nil), do: true
  defp empty_options?(%Options{local: false, expand: nil}), do: true
  defp empty_options?(%Options{local: false, expand: []}), do: true
  defp empty_options?(%Options{}), do: false

  defp presence(""), do: nil
  defp presence(value), do: value

  # The class form after the header and the id encoding.
  defp form(%Read{class: 129}), do: <<>>

  defp form(%Read{class: 130} = read) do
    <<read.field_id::unsigned-big-16, read.limit::unsigned-big-16>>
  end

  defp form(%Read{class: 131} = read) do
    cursor = read.after || <<>>

    [
      <<read.field_id::unsigned-big-16, read.limit::unsigned-big-16,
        byte_size(cursor)::unsigned-big-16>>,
      cursor
    ]
  end

  defp form(%Read{class: 132} = read) do
    <<read.field_id::unsigned-big-16>>
  end

  defp form(%Read{class: 135} = read) do
    [<<read.field_id::unsigned-big-16>>, read.lease]
  end

  defp form(%Read{class: 136} = read) do
    [<<read.field_id::unsigned-big-16, byte_size(read.key)::unsigned-big-16>>, read.key]
  end

  defp form(%Read{class: 137} = read) do
    names = Enum.map(read.fields, fn name -> <<byte_size(name)::8, name::binary>> end)
    [<<length(read.fields)::8>> | names]
  end

  defp form(%Read{class: 138} = read) do
    nearest = read.nearest

    [
      <<read.field_id::unsigned-big-16, nearest.metric::8, nearest.k::8,
        byte_size(nearest.field)::8>>,
      nearest.field,
      <<byte_size(nearest.vector)::unsigned-big-16>>,
      nearest.vector
    ]
  end

  defp form(%Read{class: 139} = read) do
    aggregate = read.aggregate
    field = aggregate.field || ""
    by = aggregate.by || ""
    cursor = read.after || <<>>

    [
      <<read.field_id::unsigned-big-16, aggregate.kind::8, byte_size(field)::8>>,
      field,
      <<byte_size(by)::8>>,
      by,
      <<read.limit::unsigned-big-16, byte_size(cursor)::unsigned-big-16>>,
      cursor
    ]
  end
end
