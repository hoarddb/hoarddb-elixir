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

defmodule Hoarddb.Bucket do
  @moduledoc """
  A handle on one bucket: the document verbs and the store verbs of the documents
  in it. It holds no connection and does no I/O until a verb is called; the
  bucket's declaration is read on first use and cached by the client.

  Every verb takes the bucket first and the options last, and answers
  `{:ok, result}` or `{:error, %Hoarddb.Client.Error{}}`; the error's message
  names the thing and the command that fixes it. Each verb has a bang variant
  (`get!/3`) that returns the result and raises the error. A read that finds
  nothing is not an error: `get/3`, `pop/4` and `store_get/5` answer `{:ok, nil}`.

  A document is a `Hoarddb.Bson.Document` or a keyword list of
  `{name, Hoarddb.Bson.Value}` pairs.

  ```elixir
  alias Hoarddb.Bson.Value

  {:ok, client} = Hoarddb.connect(seeds: ["localhost:7433"], user: "ada", password: "secret", fingerprint: "SHA256:...")
  users = Hoarddb.bucket(client, "app", "User")

  {:ok, _} = Hoarddb.Bucket.insert(users, "ada", Name: Value.string("Ada"), Age: Value.int32(36))
  {:ok, ada} = Hoarddb.Bucket.get(users, "ada")
  {:ok, _} = Hoarddb.Bucket.push(users, "ada", "Purchases", sku: Value.string("x1"))
  ```

  ## Write options

    * `:request_id` - 16 bytes; pass the id an `:unknown_outcome` error named to
      send the same write again safely.
    * `:deadline_ms` - how long the owner's write-concern wait may run.
    * `:guard` - an update or delete applies only while these scalar fields
      equal the given values.
    * `:return` - `:none` (default), `:after` (update) or `:before` (update, delete):
      the document comes back in `Hoarddb.WriteResult.document`.
    * `:timeout` - milliseconds this call may spend, refusals and waits included.

  Reads take `:timeout` (and `:request_id`) only.
  """

  import Hoarddb.Bang

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Bucket.Codec
  alias Hoarddb.Client
  alias Hoarddb.Client.BucketHeader
  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.Keyed.FieldWrite
  alias Hoarddb.Wire.Keyed.GuardTerm
  alias Hoarddb.Wire.Keyed.Write
  alias Hoarddb.Wire.KeyedRead.Read
  alias Hoarddb.Wire.Reply

  @enforce_keys [:client, :database, :name]
  defstruct [:client, :database, :name]

  @type t :: %__MODULE__{client: GenServer.server(), database: String.t(), name: String.t()}
  @type id :: String.t()
  @type document :: Document.t() | [{atom() | String.t(), Value.t()}]
  @type result(value) :: {:ok, value} | {:error, Hoarddb.Client.Error.t()}

  @limits Constants.limits()
  @max_peek Map.fetch!(@limits, "MaxPeek")
  @max_batch Map.fetch!(@limits, "MaxManyElements")
  @max_key Map.fetch!(@limits, "MaxVerbKeyBytes")
  @max_guard Map.fetch!(@limits, "MaxGuardTerms")
  @default_page 100
  @max_page 1000
  @list_opcode 218
  @count_opcode 219
  @return_modes %{none: 0, after: 1, before: 2}

  # The update operators in the order a call sends them, then the field id sorts them.
  @operators [set: 1, inc: 3, mul: 4, min: 7, max: 8, push: 5, add_to_set: 6]
  @unset 2
  @rename_to 9

  @push_queue {1, ["fifoStore", "lifoStore"],
               "push appends to a fifoStore or lifoStore field; use push_heap for a heapStore field."}
  @push_heap {1, ["heapStore"],
              "push_heap adds to a heapStore field; use push for a fifoStore or lifoStore field."}
  @push_many_queue {6, ["fifoStore", "lifoStore"],
                    "push_many appends to a fifoStore or lifoStore field; use push_heap_many for a heapStore field and put_many for a hashStore or btreeStore field."}
  @push_many_heap {6, ["heapStore"],
                   "push_heap_many adds to a heapStore field; use push_many for a fifoStore or lifoStore field and put_many for a hashStore or btreeStore field."}
  @put_many {7, ["hashStore", "btreeStore"],
             "put_many stores into a hashStore or btreeStore field; use push_many for a fifoStore or lifoStore field and push_heap_many for a heapStore field."}

  ## documents

  @doc """
  Creates document `id` with the scalar fields of `document`. An id that exists
  is refused. A field the document leaves out is absent from it.

  ```elixir
  {:ok, %Hoarddb.WriteResult{outcome: "applied"}} =
    Hoarddb.Bucket.insert(users, "ada", Name: Hoarddb.Bson.Value.string("Ada"))
  ```
  """
  @spec insert(t(), id(), document(), keyword()) :: result(Hoarddb.WriteResult.t())
  def insert(%__MODULE__{} = bucket, id, document, options \\ []),
    do: write_document(bucket, 1, "an insert", id, document, options)

  @doc """
  Creates document `id` or replaces its scalar fields; the stores the document
  carries are kept.

  ```elixir
  {:ok, _} = Hoarddb.Bucket.upsert(users, "ada", Age: Hoarddb.Bson.Value.int32(37))
  ```
  """
  @spec upsert(t(), id(), document(), keyword()) :: result(Hoarddb.WriteResult.t())
  def upsert(%__MODULE__{} = bucket, id, document, options \\ []),
    do: write_document(bucket, 3, "an upsert", id, document, options)

  @doc """
  Changes scalar fields of document `id`, which must exist. `change` is a keyword
  list of operations, each a document of field to operand: `:set`, `:inc`,
  `:mul`, `:min`, `:max`, `:push`, `:add_to_set`, `:rename` (field to the new
  field's name), and `:unset` (a list of field names).

  Options: the write options, with `:guard` and `:return` (`:after` or `:before`).

  ```elixir
  {:ok, result} =
    Hoarddb.Bucket.update(users, "ada", [inc: [Age: Hoarddb.Bson.Value.int32(1)]],
      guard: [Name: Hoarddb.Bson.Value.string("Ada")],
      return: :after
    )
  ```
  """
  @spec update(t(), id(), keyword() | map(), keyword()) :: result(Hoarddb.WriteResult.t())
  def update(%__MODULE__{} = bucket, id, change, options \\ []) do
    with {:ok, {encoded, _typed}} <- Codec.encode_id(id),
         {:ok, operations} <- operations(change),
         {:ok, return} <- return_mode(bucket, 2, options),
         {:ok, guard} <- guard_document(options) do
      build = fn header ->
        with {:ok, fields} <- update_fields(bucket, header, operations),
             {:ok, terms} <- guard_terms(bucket, header, guard) do
          {:ok, %{write_base(header, 2, encoded) | fields: fields, guard: terms, return: return}}
        end
      end

      bucket |> Codec.keyed(encoded, true, options, build) |> Codec.answer(&Codec.write_result/1)
    end
  end

  @doc """
  Removes document `id` and the stores it carries.

  Options: the write options, with `:guard` and `return: :before` to get the
  removed document back.

  ```elixir
  {:ok, result} = Hoarddb.Bucket.delete(users, "ada", return: :before)
  ```
  """
  @spec delete(t(), id(), keyword()) :: result(Hoarddb.WriteResult.t())
  def delete(%__MODULE__{} = bucket, id, options \\ []) do
    with {:ok, {encoded, _typed}} <- Codec.encode_id(id),
         {:ok, return} <- return_mode(bucket, 4, options),
         {:ok, guard} <- guard_document(options) do
      build = fn header ->
        with {:ok, terms} <- guard_terms(bucket, header, guard) do
          {:ok, %{write_base(header, 4, encoded) | guard: terms, return: return}}
        end
      end

      bucket |> Codec.keyed(encoded, true, options, build) |> Codec.answer(&Codec.write_result/1)
    end
  end

  @doc """
  Reads document `id` as stored: its scalar fields, not its stores. A document
  that does not exist is `{:ok, nil}`.

  ```elixir
  {:ok, ada} = Hoarddb.Bucket.get(users, "ada")
  ```
  """
  @spec get(t(), id(), keyword()) :: result(Document.t() | nil)
  def get(%__MODULE__{} = bucket, id, options \\ []),
    do: read_document(bucket, id, 129, nil, options)

  @doc """
  Reads only the id and the named scalar fields of document `id`; `{:ok, nil}`
  when there is none.

  ```elixir
  {:ok, partial} = Hoarddb.Bucket.get_fields(users, "ada", ["Name"])
  ```
  """
  @spec get_fields(t(), id(), [String.t()], keyword()) :: result(Document.t() | nil)
  def get_fields(%__MODULE__{} = bucket, id, fields, options \\ []) when is_list(fields),
    do: read_document(bucket, id, 137, fields, options)

  @doc """
  Reads one page of the bucket's documents, optionally those whose scalar fields
  equal the members of `:filter`. It is the one read that is O(documents): page
  with the returned cursor.

  **A list answers for the member the client is connected to only**: it is
  node-local, so a document that lives on another member is not in it. `count/2`
  is the exact count across the ring.

  Options: `:filter`, `:fields` (the scalar fields to return), `:limit`,
  `:cursor` (from the previous page) and `:timeout`.

  ```elixir
  {:ok, %Hoarddb.EntryPage{entries: entries, more: more}} =
    Hoarddb.Bucket.list(users, filter: [Age: Hoarddb.Bson.Value.int32(36)], limit: 50)
  ```
  """
  @spec list(t(), keyword()) :: result(Hoarddb.EntryPage.t())
  def list(%__MODULE__{} = bucket, options \\ []) do
    with {:ok, filter} <- optional_document(Keyword.get(options, :filter)) do
      request = %Canonical.List{
        database: bucket.database,
        bucket: bucket.name,
        filter: filter,
        fields: Keyword.get(options, :fields),
        limit: Keyword.get(options, :limit),
        cursor: Keyword.get(options, :cursor)
      }

      ask(bucket, @list_opcode, fn -> Canonical.encode_list(request) end, options, fn reply ->
        %Hoarddb.EntryPage{
          entries: Codec.entries(reply),
          more: Reply.more(reply),
          cursor: Reply.cursor(reply)
        }
      end)
    end
  end

  @doc """
  Counts the documents of the bucket, or those that equal the members of
  `:filter`. The count is exact: the node asked adds up every member's share.

  ```elixir
  {:ok, total} = Hoarddb.Bucket.count(users)
  ```
  """
  @spec count(t(), keyword()) :: result(non_neg_integer())
  def count(%__MODULE__{} = bucket, options \\ []) do
    with {:ok, filter} <- optional_document(Keyword.get(options, :filter)) do
      request = %Canonical.Count{database: bucket.database, bucket: bucket.name, filter: filter}

      ask(bucket, @count_opcode, fn -> Canonical.encode_count(request) end, options, fn reply ->
        Reply.count(reply) || 0
      end)
    end
  end

  ## store handles

  @doc """
  A `Hoarddb.Store` handle on the store field `field` of document `id`. It sends
  the same frames as the verbs of this module that take both.

  ```elixir
  purchases = Hoarddb.Bucket.store(users, "ada", "Purchases")
  {:ok, _} = Hoarddb.Store.push(purchases, sku: Hoarddb.Bson.Value.string("x1"))
  ```
  """
  @spec store(t(), id(), String.t()) :: Hoarddb.Store.t()
  def store(%__MODULE__{} = bucket, id, field),
    do: %Hoarddb.Store{bucket: bucket, id: id, field: field}

  ## fifo, lifo and heap

  @doc """
  Appends `element` to the fifoStore or lifoStore field. A heapStore field is
  refused before anything is sent, naming `push_heap/6`.

  ```elixir
  {:ok, _} = Hoarddb.Bucket.push(users, "ada", "Purchases", sku: Hoarddb.Bson.Value.string("x1"))
  ```
  """
  @spec push(t(), id(), String.t(), document(), keyword()) :: result(Hoarddb.WriteResult.t())
  def push(%__MODULE__{} = bucket, id, field, element, options \\ []) do
    with {:ok, bytes} <- element_bytes(element) do
      write_store(
        bucket,
        id,
        field,
        @push_queue,
        argument("ElementArgDoc", %{"v" => bytes}),
        options
      )
    end
  end

  @doc """
  Appends `elements` in list order to the fifoStore or lifoStore field, all of
  them or none. 1 to 1000 elements in an argument of at most 1 MiB.

  ```elixir
  {:ok, _} = Hoarddb.Bucket.push_many(users, "ada", "Photos", [[n: Hoarddb.Bson.Value.int32(1)], [n: Hoarddb.Bson.Value.int32(2)]])
  ```
  """
  @spec push_many(t(), id(), String.t(), [document()], keyword()) ::
          result(Hoarddb.WriteResult.t())
  def push_many(%__MODULE__{} = bucket, id, field, elements, options \\ []) do
    with :ok <- check_batch(elements, "push_many"),
         {:ok, all} <- all_bytes(elements) do
      write_store(
        bucket,
        id,
        field,
        @push_many_queue,
        argument("ElementsArgDoc", %{"vs" => all}),
        options
      )
    end
  end

  @doc """
  Adds `element` to the heapStore field under `entry_id` at `priority`. The same
  pair overwrites; the same entry id at another priority is a second element. The
  heap hands out the highest priority first.

  ```elixir
  {:ok, _} = Hoarddb.Bucket.push_heap(users, "ada", "Books", "job-1", 5, title: Hoarddb.Bson.Value.string("a"))
  ```
  """
  @spec push_heap(t(), id(), String.t(), String.t(), integer(), document(), keyword()) ::
          result(Hoarddb.WriteResult.t())
  def push_heap(%__MODULE__{} = bucket, id, field, entry_id, priority, element, options \\ []) do
    with {:ok, members} <- heap_members(entry_id, priority, element) do
      write_store(bucket, id, field, @push_heap, argument("HeapPushArgDoc", members), options)
    end
  end

  @doc """
  Adds `entries` (`{entry_id, priority, element}` tuples) to the heapStore field,
  all of them or none, under the limits of `push_many/5`.

  ```elixir
  {:ok, _} = Hoarddb.Bucket.push_heap_many(users, "ada", "Books", [{"a", 1, []}, {"b", 2, []}])
  ```
  """
  @spec push_heap_many(t(), id(), String.t(), [{String.t(), integer(), document()}], keyword()) ::
          result(Hoarddb.WriteResult.t())
  def push_heap_many(%__MODULE__{} = bucket, id, field, entries, options \\ []) do
    with :ok <- check_batch(entries, "push_heap_many"),
         {:ok, members} <- all_heap_members(entries) do
      write_store(
        bucket,
        id,
        field,
        @push_many_heap,
        argument("HeapElementsArgDoc", %{"es" => members}),
        options
      )
    end
  end

  @doc """
  Removes and returns the next element of a fifoStore (the oldest), lifoStore
  (the newest) or heapStore (the highest priority) field; `{:ok, nil}` when the
  store is empty.

  ```elixir
  {:ok, oldest} = Hoarddb.Bucket.pop(users, "ada", "Purchases")
  ```
  """
  @spec pop(t(), id(), String.t(), keyword()) :: result(Document.t() | nil)
  def pop(%__MODULE__{} = bucket, id, field, options \\ []) do
    bucket
    |> write_store(id, field, {2, [], ""}, {:ok, nil}, options, &Codec.one_document/1)
  end

  @doc """
  Removes and returns up to `count` elements of a fifoStore, lifoStore or
  heapStore field in one write, in the order that many pops would take them. An
  empty store gives an empty list. `count` is 1 to 100.

  ```elixir
  {:ok, elements} = Hoarddb.Bucket.pop_n(users, "ada", "Purchases", 10)
  ```
  """
  @spec pop_n(t(), id(), String.t(), pos_integer(), keyword()) :: result([Document.t()])
  def pop_n(%__MODULE__{} = bucket, id, field, count, options \\ []) do
    with :ok <- check_count(count, "pop_n", "pop again for more") do
      write_store(
        bucket,
        id,
        field,
        {2, [], ""},
        argument("PopArgDoc", %{"n" => count}),
        options,
        &Codec.documents/1
      )
    end
  end

  @doc """
  Returns up to `count` elements a pop would take, next first, without removing
  them. A heapStore's page also carries the entry ids and priorities. `count` is
  1 to 100; to read more, page with `store_list/4`.

  ```elixir
  {:ok, %Hoarddb.ElementPage{elements: next}} = Hoarddb.Bucket.peek(users, "ada", "Purchases", 5)
  ```
  """
  @spec peek(t(), id(), String.t(), pos_integer(), keyword()) :: result(Hoarddb.ElementPage.t())
  def peek(%__MODULE__{} = bucket, id, field, count, options \\ []) do
    with :ok <- check_count(count, "peek", "to read more, page with store_list/4") do
      store_read(bucket, id, field, 130, &%{&1 | limit: count}, options, &Codec.element_page/1)
    end
  end

  ## hash and btree

  @doc """
  Stores `element` under `key` in the hashStore or btreeStore field, replacing an
  element that has the key. A key is 1 to 1024 bytes.

  ```elixir
  {:ok, _} = Hoarddb.Bucket.put(users, "ada", "Friends", "bob", since: Hoarddb.Bson.Value.int32(2020))
  ```
  """
  @spec put(t(), id(), String.t(), String.t(), document(), keyword()) ::
          result(Hoarddb.WriteResult.t())
  def put(%__MODULE__{} = bucket, id, field, key, element, options \\ []) do
    with {:ok, members} <- keyed_members(key, element) do
      write_store(bucket, id, field, {4, [], ""}, argument("PutArgDoc", members), options)
    end
  end

  @doc """
  Stores each `{key, element}` under its key in the hashStore or btreeStore field,
  all of them or none. A key named twice is refused by the owner, naming both
  indexes.

  ```elixir
  {:ok, _} = Hoarddb.Bucket.put_many(users, "ada", "Friends", [{"bob", []}, {"eve", []}])
  ```
  """
  @spec put_many(t(), id(), String.t(), [{String.t(), document()}], keyword()) ::
          result(Hoarddb.WriteResult.t())
  def put_many(%__MODULE__{} = bucket, id, field, entries, options \\ []) do
    with :ok <- check_batch(entries, "put_many"),
         {:ok, members} <- all_keyed_members(entries) do
      write_store(
        bucket,
        id,
        field,
        @put_many,
        argument("KeyedElementsArgDoc", %{"kvs" => members}),
        options
      )
    end
  end

  @doc """
  Reads the element a hashStore or btreeStore field holds under `key` (or a
  heapStore under that entry id) without removing it; `{:ok, nil}` when there is
  none.

  ```elixir
  {:ok, bob} = Hoarddb.Bucket.store_get(users, "ada", "Friends", "bob")
  ```
  """
  @spec store_get(t(), id(), String.t(), String.t(), keyword()) :: result(Document.t() | nil)
  def store_get(%__MODULE__{} = bucket, id, field, key, options \\ []) do
    with :ok <- check_key(key, "key") do
      store_read(bucket, id, field, 136, &%{&1 | key: key}, options, &Codec.one_document/1)
    end
  end

  @doc """
  Removes and returns the element stored under `key` in a hashStore or btreeStore
  field; `{:ok, nil}` when there is none.

  ```elixir
  {:ok, bob} = Hoarddb.Bucket.take(users, "ada", "Friends", "bob")
  ```
  """
  @spec take(t(), id(), String.t(), String.t(), keyword()) :: result(Document.t() | nil)
  def take(%__MODULE__{} = bucket, id, field, key, options \\ []) do
    with :ok <- check_key(key, "key") do
      write_store(
        bucket,
        id,
        field,
        {3, [], ""},
        argument("TakeKeyArgDoc", %{"k" => key}),
        options,
        &Codec.one_document/1
      )
    end
  end

  @doc """
  Adds to the numbers of the element stored under `key` in a hashStore or
  btreeStore field, creating the element when absent. It is one write at the
  owner, so two callers never lose an add. `increments` maps a dotted path of at
  most three levels to the number to add (int32, int64 or double; a counter may go
  negative).

  ```elixir
  {:ok, _} = Hoarddb.Bucket.inc(users, "ada", "Recipes", "pasta", views: Hoarddb.Bson.Value.int32(1))
  ```
  """
  @spec inc(t(), id(), String.t(), String.t(), document(), keyword()) ::
          result(Hoarddb.WriteResult.t())
  def inc(%__MODULE__{} = bucket, id, field, key, increments, options \\ []),
    do: inc_verb(bucket, id, field, key, increments, false, options, &Codec.write_result/1)

  @doc """
  Is `inc/6` that also returns the element as it stands after the add.

  ```elixir
  {:ok, %Hoarddb.IncResult{element: now}} =
    Hoarddb.Bucket.inc_after(users, "ada", "Recipes", "pasta", views: Hoarddb.Bson.Value.int32(1))
  ```
  """
  @spec inc_after(t(), id(), String.t(), String.t(), document(), keyword()) ::
          result(Hoarddb.IncResult.t())
  def inc_after(%__MODULE__{} = bucket, id, field, key, increments, options \\ []) do
    shape = fn reply ->
      %Hoarddb.IncResult{element: elements_one(reply), write: Codec.write_result(reply)}
    end

    inc_verb(bucket, id, field, key, increments, true, options, shape)
  end

  ## reading a whole store

  @doc """
  Reads one page of the store field: `:limit` elements (1 to 1000, default 100)
  after `:cursor`.

  ```elixir
  {:ok, %Hoarddb.ElementPage{elements: elements, more: more}} =
    Hoarddb.Bucket.store_list(users, "ada", "Purchases", limit: 50)
  ```
  """
  @spec store_list(t(), id(), String.t(), keyword()) :: result(Hoarddb.ElementPage.t())
  def store_list(%__MODULE__{} = bucket, id, field, options \\ []) do
    page = Keyword.get(options, :limit) || @default_page

    if is_integer(page) and page in 1..@max_page do
      fill = &%{&1 | limit: page, after: Keyword.get(options, :cursor)}
      store_read(bucket, id, field, 131, fill, options, &Codec.element_page/1)
    else
      {:error,
       Codec.bad_option(
         "store_list asks for #{inspect(page)} elements. Fix: ask for 1 to #{@max_page}, or leave :limit out for #{@default_page}."
       )}
    end
  end

  @doc """
  The number of elements in the store field; a blobStore field answers it too.

  ```elixir
  {:ok, 7} = Hoarddb.Bucket.store_count(users, "ada", "Purchases")
  ```
  """
  @spec store_count(t(), id(), String.t(), keyword()) :: result(non_neg_integer())
  def store_count(%__MODULE__{} = bucket, id, field, options \\ []),
    do: store_read(bucket, id, field, 132, & &1, options, &(Reply.count(&1) || 0))

  bang(:insert, 3)
  bang(:upsert, 3)
  bang(:update, 3)
  bang(:delete, 2)
  bang(:get, 2)
  bang(:get_fields, 3)
  bang(:list, 1)
  bang(:count, 1)
  bang(:push, 4)
  bang(:push_many, 4)
  bang(:push_heap, 6)
  bang(:push_heap_many, 4)
  bang(:pop, 3)
  bang(:pop_n, 4)
  bang(:peek, 4)
  bang(:put, 5)
  bang(:put_many, 4)
  bang(:store_get, 4)
  bang(:take, 4)
  bang(:inc, 5)
  bang(:inc_after, 5)
  bang(:store_list, 3)
  bang(:store_count, 3)

  ## requests

  defp write_base(%BucketHeader{} = header, class, encoded) do
    %Write{
      class: class,
      bucket_id: header.bucket_id,
      decl_version: header.decl_version,
      schema_seen: header.schema_version_seen,
      enc_id: encoded
    }
  end

  defp read_base(%BucketHeader{} = header, class, encoded) do
    %Read{
      class: class,
      bucket_id: header.bucket_id,
      decl_version: header.decl_version,
      schema_seen: header.schema_version_seen,
      enc_id: encoded
    }
  end

  defp where(%__MODULE__{database: database, name: name}), do: "#{database}.#{name}"

  defp write_document(bucket, class, noun, id, document, options) do
    with {:ok, {encoded, typed_id}} <- Codec.encode_id(id),
         {:ok, document} <- Codec.to_document(document),
         :ok <- no_guard(noun, options) do
      build = fn header ->
        with {:ok, fields} <- scalar_fields(bucket, header, document) do
          {:ok, %{write_base(header, class, encoded) | id_value: typed_id, fields: fields}}
        end
      end

      bucket |> Codec.keyed(encoded, true, options, build) |> Codec.answer(&Codec.write_result/1)
    end
  end

  defp no_guard(noun, options) do
    if Keyword.get(options, :guard) != nil or Keyword.get(options, :return, :none) != :none do
      article = String.capitalize(noun)

      {:error,
       Codec.refused(
         "INVALID_ARGUMENT",
         "#{article} takes no :guard or :return. Fix: use insert/4, which refuses a duplicate id, or update/4 with a :guard to change a document only while it holds the values you expect."
       )}
    else
      :ok
    end
  end

  defp read_document(bucket, id, class, fields, options) do
    with {:ok, {encoded, _typed}} <- Codec.encode_id(id) do
      build = fn header -> {:ok, %{read_base(header, class, encoded) | fields: fields}} end

      bucket
      |> Codec.keyed(encoded, false, options, build)
      |> Codec.answer(&Codec.one_document/1)
    end
  end

  # A list or a count: any node can answer it, so it goes to the node the client is
  # connected to.
  defp ask(bucket, opcode, encode, options, shape) do
    payload = encode.()

    bucket.client
    |> Client.ask(opcode, payload, Keyword.take(options, [:request_id, :timeout]))
    |> Codec.answer(shape)
  rescue
    error in [Canonical.Refusal, ArgumentError] ->
      {:error, Codec.bad_option(Exception.message(error))}
  end

  defp write_store(bucket, id, field, verb, argument, options, shape \\ &Codec.write_result/1)

  defp write_store(_bucket, _id, _field, _verb, {:error, _error} = error, _options, _shape),
    do: error

  defp write_store(bucket, id, field, {verb, types, fix}, {:ok, argument}, options, shape) do
    with {:ok, {encoded, _typed}} <- Codec.encode_id(id),
         :ok <- check_field_name(field) do
      build = fn header ->
        with {:ok, declared} <- store_field(bucket, header, field),
             :ok <- check_type(bucket, declared, types, fix) do
          fields = [%FieldWrite{id: declared.id, verb: verb, argument: argument}]
          {:ok, %{write_base(header, 5, encoded) | fields: fields}}
        end
      end

      bucket |> Codec.keyed(encoded, true, options, build) |> Codec.answer(shape)
    end
  end

  defp store_read(bucket, id, field, class, fill, options, shape) do
    with {:ok, {encoded, _typed}} <- Codec.encode_id(id),
         :ok <- check_field_name(field) do
      build = fn header ->
        with {:ok, declared} <- store_field(bucket, header, field) do
          {:ok, fill.(%{read_base(header, class, encoded) | field_id: declared.id})}
        end
      end

      bucket |> Codec.keyed(encoded, false, options, build) |> Codec.answer(shape)
    end
  end

  defp inc_verb(bucket, id, field, key, increments, return_after?, options, shape) do
    with :ok <- check_key(key, "key"),
         {:ok, sorted} <- increments_bytes(increments) do
      members = %{"k" => key, "v" => sorted, "r" => if(return_after?, do: true)}
      write_store(bucket, id, field, {5, [], ""}, argument("IncArgDoc", members), options, shape)
    end
  end

  defp elements_one(reply) do
    case Reply.elements(reply) do
      [bytes] -> Hoarddb.Bson.Reader.read(bytes)
      _none -> nil
    end
  end

  ## fields

  defp declared(%BucketHeader{fields: fields}, stores?) do
    names =
      for field <- fields,
          field.name != "_id_",
          store_type?(field.type) == stores?,
          do: "#{field.name} #{field.type}"

    if names == [], do: "none", else: Enum.join(names, ", ")
  end

  defp store_type?(type), do: String.ends_with?(type, "Store")

  defp field_named(%BucketHeader{fields: fields}, name),
    do: Enum.find(fields, &(&1.name == name))

  # The declared scalar field of a name. An undeclared name is the client's cue to
  # read the header again; a store is refused.
  defp scalar_field(bucket, header, name, use) do
    case field_named(header, name) do
      nil ->
        {:undeclared, undeclared_scalar(bucket, header, name)}

      %{name: "_id_"} ->
        {:undeclared, undeclared_scalar(bucket, header, name)}

      %{type: type} = field ->
        if store_type?(type) do
          {:error,
           Codec.refused(
             "FIELD_TYPE",
             "Field \"#{name}\" of bucket #{where(bucket)} is a #{type}, so it cannot be #{use}. " <>
               "Fix: write a store with push/5, put/6 or push_heap/7 after the document exists."
           )}
        else
          {:ok, field}
        end
    end
  end

  defp undeclared_scalar(bucket, header, name) do
    "Bucket #{where(bucket)} declares no field \"#{name}\". Its scalar fields are: #{declared(header, false)}. " <>
      "Check the spelling, or add it with 'alter bucket #{bucket.name} in #{bucket.database} { add #{name} <type> }'; " <>
      "the document id is the id argument, not a field."
  end

  defp store_field(bucket, header, name) do
    case field_named(header, name) do
      nil ->
        {:undeclared,
         "Bucket #{where(bucket)} declares no field \"#{name}\". Its store fields are: #{declared(header, true)}. " <>
           "Add one with 'alter bucket #{bucket.name} in #{bucket.database} { add #{name} <type> }', or check the spelling."}

      %{type: type} = field ->
        if store_type?(type) do
          {:ok, field}
        else
          {:error,
           Codec.refused(
             "FIELD_TYPE",
             "Field \"#{name}\" of bucket #{where(bucket)} is a #{type}, not a store. Its store fields are: #{declared(header, true)}. " <>
               "Fix: write a scalar with insert/4, upsert/4 or update/4."
           )}
        end
    end
  end

  defp check_type(_bucket, _declared, [], _fix), do: :ok

  defp check_type(bucket, %{name: name, type: type}, types, fix) do
    if type in types do
      :ok
    else
      {:error,
       Codec.refused(
         "FIELD_TYPE",
         "#{name} is a #{type}, not a #{Enum.join(types, " or a ")} (bucket #{where(bucket)}). #{fix}"
       )}
    end
  end

  defp check_field_name(field) when is_binary(field), do: :ok

  defp check_field_name(other) do
    {:error,
     Codec.bad_option(
       "The store field must be named by text and #{inspect(other)} is not. Fix: pass the field's name, such as \"Purchases\"."
     )}
  end

  defp scalar_fields(bucket, header, document) do
    document
    |> Document.to_list()
    |> Enum.reduce_while({:ok, []}, fn {name, value}, {:ok, taken} ->
      case scalar_field(bucket, header, name, "a member of a document") do
        {:ok, field} ->
          {:cont, {:ok, [%FieldWrite{id: field.id, value: Codec.typed(value)} | taken]}}

        other ->
          {:halt, other}
      end
    end)
    |> sorted()
  end

  defp sorted({:ok, fields}), do: {:ok, Enum.sort_by(fields, & &1.id)}
  defp sorted(other), do: other

  ## update

  defp operations(change) when is_list(change) or is_map(change) do
    known = Keyword.keys(@operators) ++ [:unset, :rename]

    Enum.reduce_while(change, {:ok, []}, fn {kind, operand}, {:ok, taken} ->
      with true <- kind in known,
           {:ok, shaped} <- operand_of(kind, operand) do
        {:cont, {:ok, [{kind, shaped} | taken]}}
      else
        false ->
          {:halt,
           {:error,
            Codec.bad_option(
              "#{inspect(kind)} is not an update operation. Fix: use one of #{inspect(known)}."
            )}}

        {:error, _error} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, taken} -> {:ok, Enum.reverse(taken)}
      other -> other
    end
  end

  defp operations(other) do
    {:error,
     Codec.bad_option(
       "An update's change is a keyword list such as [set: [Name: value]] and #{inspect(other)} is not. Fix: pass update(id, set: [Age: 31])."
     )}
  end

  defp operand_of(:unset, names) when is_list(names) do
    if Enum.all?(names, &is_binary/1),
      do: {:ok, names},
      else: {:error, Codec.bad_option("unset takes a list of field names. Fix: pass [\"Age\"].")}
  end

  defp operand_of(:unset, _other),
    do: {:error, Codec.bad_option("unset takes a list of field names. Fix: pass [\"Age\"].")}

  defp operand_of(_kind, operand), do: Codec.to_document(operand)

  defp update_fields(bucket, header, operations) do
    ordered =
      for {kind, code} <- @operators,
          {^kind, document} <- operations,
          {name, value} <- Document.to_list(document),
          do: {code, name, value, kind}

    unsets = for {:unset, names} <- operations, name <- names, do: {@unset, name, nil, :unset}

    renames =
      for {:rename, document} <- operations,
          {name, value} <- Document.to_list(document),
          do: {@rename_to, name, value, :rename}

    (ordered ++ unsets ++ renames)
    |> Enum.reduce_while({:ok, []}, fn operation, {:ok, taken} ->
      case update_field(bucket, header, operation, taken) do
        {:ok, field} -> {:cont, {:ok, [field | taken]}}
        other -> {:halt, other}
      end
    end)
    |> sorted()
  end

  defp update_field(bucket, header, {code, name, operand, kind}, taken) do
    with {:ok, field} <- scalar_field(bucket, header, name, "changed by an update"),
         :ok <- refuse_twice(bucket, taken, field, name),
         :ok <- refuse_modifier(bucket, kind, name, operand),
         {:ok, value} <- operand_bytes(bucket, header, kind, name, operand) do
      {:ok, %FieldWrite{id: field.id, op: code, value: value}}
    end
  end

  defp refuse_twice(bucket, taken, field, name) do
    if Enum.any?(taken, &(&1.id == field.id)) do
      {:error,
       Codec.refused(
         "INVALID_ARGUMENT",
         "Field \"#{name}\" of bucket #{where(bucket)} is named by two operations. Fix: send one operation for each field."
       )}
    else
      :ok
    end
  end

  # A push or an add-to-set appends one plain value; an operand with $ members would be modifiers.
  defp refuse_modifier(bucket, kind, name, %Value{type: :document, payload: %Document{} = inner})
       when kind in [:push, :add_to_set] do
    case Enum.find(Document.to_list(inner), fn {member, _} -> String.starts_with?(member, "$") end) do
      nil ->
        :ok

      {member, _} ->
        {:error,
         Codec.refused(
           "INVALID_ARGUMENT",
           "#{kind} of \"#{name}\" in #{where(bucket)} does not take #{member}: only one plain value is appended. Fix: send the value itself, or one update for each value."
         )}
    end
  end

  defp refuse_modifier(_bucket, _kind, _name, _operand), do: :ok

  defp operand_bytes(_bucket, _header, :unset, _name, nil), do: {:ok, nil}

  defp operand_bytes(bucket, header, :rename, name, %Value{type: :string, payload: target}) do
    case field_named(header, target) do
      nil ->
        {:error,
         Codec.refused(
           "INVALID_ARGUMENT",
           "Rename of \"#{name}\" in #{where(bucket)}: \"#{target}\" is not a declared field, and a field cannot get a name the bucket does not declare. " <>
             "Fix: declare it first with 'alter bucket #{bucket.name} in #{bucket.database} { add #{target} <type> }' (scalar fields: #{declared(header, false)})."
         )}

      %{id: id} ->
        {:ok, <<id::unsigned-big-16>>}
    end
  end

  defp operand_bytes(_bucket, _header, :rename, name, %Value{type: type}) do
    {:error,
     Codec.refused(
       "INVALID_ARGUMENT",
       "Rename of \"#{name}\" needs the target field's name as a string, got #{type}. Fix: send [#{name}: Hoarddb.Bson.Value.string(\"<declared field>\")]."
     )}
  end

  defp operand_bytes(_bucket, _header, _kind, _name, %Value{} = value),
    do: {:ok, Codec.typed(value)}

  ## guard and return

  defp return_mode(bucket, class, options) do
    case Keyword.get(options, :return, :none) do
      :after when class == 4 ->
        {:error,
         Codec.refused(
           "INVALID_ARGUMENT",
           "A delete of #{where(bucket)} has no after. Fix: use return: :before to get the document back."
         )}

      mode when mode in [:none, :after, :before] ->
        {:ok, Map.fetch!(@return_modes, mode)}

      other ->
        {:error,
         Codec.refused(
           "INVALID_ARGUMENT",
           "Return mode #{inspect(other)} is not :none, :after or :before. Fix: use one of those."
         )}
    end
  end

  defp guard_document(options), do: optional_document(Keyword.get(options, :guard))

  defp optional_document(nil), do: {:ok, nil}
  defp optional_document(given), do: Codec.to_document(given)

  defp guard_terms(_bucket, _header, nil), do: {:ok, []}

  defp guard_terms(bucket, header, %Document{} = guard) do
    entries = Document.to_list(guard)

    if length(entries) > @max_guard do
      {:error,
       Codec.refused(
         "INVALID_ARGUMENT",
         "A guard on #{where(bucket)} names #{length(entries)} fields and the most it may name is #{@max_guard}. Fix: split the check into two writes."
       )}
    else
      entries
      |> Enum.reduce_while({:ok, []}, fn {name, value}, {:ok, taken} ->
        case scalar_field(bucket, header, name, "guarded: a guard compares scalar fields") do
          {:ok, field} ->
            {:cont, {:ok, [%GuardTerm{id: field.id, value: Codec.typed(value)} | taken]}}

          other ->
            {:halt, other}
        end
      end)
      |> case do
        {:ok, terms} -> {:ok, Enum.sort_by(terms, & &1.id)}
        other -> other
      end
    end
  end

  ## store arguments

  defp argument(document, members) do
    {:ok, Canonical.write(document, members)}
  rescue
    error in [Canonical.Refusal, ArgumentError] ->
      {:error, Codec.bad_option(Exception.message(error))}
  end

  defp element_bytes(element) do
    with {:ok, document} <- Codec.to_document(element), do: {:ok, Writer.write(document)}
  end

  defp all_bytes(elements), do: collect(elements, &element_bytes/1)

  defp heap_members(entry_id, priority, element) do
    with :ok <- check_key(entry_id, "entry id"),
         :ok <- check_priority(priority),
         {:ok, bytes} <- element_bytes(element) do
      {:ok, %{"p" => priority, "e" => entry_id, "v" => bytes}}
    end
  end

  defp all_heap_members(entries) do
    collect(entries, fn
      {entry_id, priority, element} ->
        heap_members(entry_id, priority, element)

      other ->
        {:error,
         Codec.bad_option(
           "A heap entry is {entry_id, priority, element}, not #{inspect(other)}. Fix: pass {\"id\", 5, \"element\"}."
         )}
    end)
  end

  defp keyed_members(key, element) do
    with :ok <- check_key(key, "key"),
         {:ok, bytes} <- element_bytes(element) do
      {:ok, %{"k" => key, "v" => bytes}}
    end
  end

  defp all_keyed_members(entries) do
    collect(entries, fn
      {key, element} ->
        keyed_members(key, element)

      other ->
        {:error,
         Codec.bad_option(
           "A keyed entry is {key, element}, not #{inspect(other)}. Fix: pass {\"key\", \"element\"}."
         )}
    end)
  end

  defp collect(items, shape) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, taken} ->
      case shape.(item) do
        {:ok, shaped} -> {:cont, {:ok, [shaped | taken]}}
        {:error, _error} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, taken} -> {:ok, Enum.reverse(taken)}
      error -> error
    end
  end

  # The increments document of an inc: the dotted paths in sorted order, so one call
  # has one byte form, each with a number the owner can add.
  defp increments_bytes(increments) do
    with {:ok, document} <- Codec.to_document(increments) do
      entries = document |> Document.to_list() |> Enum.sort_by(fn {path, _} -> path end)

      case Enum.find(entries, fn {_path, %Value{type: type}} ->
             type not in [:int32, :int64, :double]
           end) do
        nil ->
          {:ok, Writer.write(Document.new(entries))}

        {path, %Value{type: type}} ->
          {:error,
           Codec.bad_option(
             "An inc takes numbers and the amount for \"#{path}\" is #{type}. Fix: send an int32, int64 or double; a decimal is refused, so keep money in integer minor units."
           )}
      end
    end
  end

  ## limits

  defp check_key(key, name) when is_binary(key) do
    if byte_size(key) in 1..@max_key do
      :ok
    else
      {:error,
       Codec.bad_option(
         "The #{name} is #{byte_size(key)} bytes and a key takes 1 to #{@max_key}. Fix: use a shorter key, or a non-empty one."
       )}
    end
  end

  defp check_key(other, name) do
    {:error,
     Codec.bad_option(
       "The #{name} must be text and #{inspect(other)} is not. Fix: pass a string."
     )}
  end

  defp check_priority(priority) when is_integer(priority) do
    if priority > -9_223_372_036_854_775_808 and priority <= 9_223_372_036_854_775_807 do
      :ok
    else
      {:error,
       Codec.bad_option(
         "A heap priority is any int64 except the smallest. Fix: use a priority above -9223372036854775808."
       )}
    end
  end

  defp check_priority(other) do
    {:error,
     Codec.bad_option(
       "A heap priority is an integer and #{inspect(other)} is not. Fix: pass a priority such as 5."
     )}
  end

  defp check_batch(items, verb) when is_list(items) do
    if length(items) in 1..@max_batch do
      :ok
    else
      {:error,
       Codec.bad_option(
         "#{verb} takes 1 to #{@max_batch} elements and this call has #{length(items)}. Fix: send a longer list as several calls."
       )}
    end
  end

  defp check_batch(other, verb) do
    {:error,
     Codec.bad_option(
       "#{verb} takes a list and #{inspect(other)} is not one. Fix: wrap the entries in a list, [entry]."
     )}
  end

  defp check_count(count, verb, advice) do
    if is_integer(count) and count in 1..@max_peek do
      :ok
    else
      {:error,
       Codec.bad_option(
         "#{verb} asks for #{inspect(count)} elements. Fix: ask for 1 to #{@max_peek}; #{advice}."
       )}
    end
  end
end
