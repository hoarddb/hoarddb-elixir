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

defmodule Hoarddb.Store do
  @moduledoc """
  A handle on one store field of one document: the same verbs as
  `Hoarddb.Bucket`'s store verbs, without the `(id, field)` arguments. It sends
  the same frames as the flat calls.

  ```elixir
  purchases = Hoarddb.Bucket.store(users, "ada", "Purchases")
  {:ok, _} = Hoarddb.Store.push(purchases, sku: Hoarddb.Bson.Value.string("x1"))
  {:ok, newest} = Hoarddb.Store.peek(purchases, 1)
  ```

  Which verb answers which store type is the server's rule: `push/3` is fifo and
  lifo, `push_heap/5` heap, `put/4` hash and btree. A verb on the wrong type is
  refused before anything is sent, naming the verb to use. Every verb has a bang
  variant that raises `Hoarddb.Client.Error`.
  """

  import Hoarddb.Bang

  alias Hoarddb.Bucket

  @enforce_keys [:bucket, :id, :field]
  defstruct [:bucket, :id, :field]

  @type t :: %__MODULE__{bucket: Bucket.t(), id: Bucket.id(), field: String.t()}

  @doc """
  Appends `element` to a fifo or lifo field; see `Hoarddb.Bucket.push/5`.

  ```elixir
  {:ok, _} = Hoarddb.Store.push(purchases, sku: Hoarddb.Bson.Value.string("x1"))
  ```
  """
  def push(%__MODULE__{} = store, element, options \\ []),
    do: Bucket.push(store.bucket, store.id, store.field, element, options)

  @doc """
  Appends elements to a fifo or lifo field, all or none; see `Hoarddb.Bucket.push_many/5`.

  ```elixir
  {:ok, _} = Hoarddb.Store.push_many(purchases, [[n: Hoarddb.Bson.Value.int32(1)]])
  ```
  """
  def push_many(%__MODULE__{} = store, elements, options \\ []),
    do: Bucket.push_many(store.bucket, store.id, store.field, elements, options)

  @doc """
  Adds an element to a heap field; see `Hoarddb.Bucket.push_heap/7`.

  ```elixir
  {:ok, _} = Hoarddb.Store.push_heap(books, "job-1", 5, [])
  ```
  """
  def push_heap(%__MODULE__{} = store, entry_id, priority, element, options \\ []),
    do:
      Bucket.push_heap(store.bucket, store.id, store.field, entry_id, priority, element, options)

  @doc """
  Adds `{entry_id, priority, element}` entries to a heap field; see `Hoarddb.Bucket.push_heap_many/5`.

  ```elixir
  {:ok, _} = Hoarddb.Store.push_heap_many(books, [{"a", 1, []}])
  ```
  """
  def push_heap_many(%__MODULE__{} = store, entries, options \\ []),
    do: Bucket.push_heap_many(store.bucket, store.id, store.field, entries, options)

  @doc """
  Removes and returns the next element, or `{:ok, nil}`; see `Hoarddb.Bucket.pop/4`.

  ```elixir
  {:ok, next} = Hoarddb.Store.pop(purchases)
  ```
  """
  def pop(%__MODULE__{} = store, options \\ []),
    do: Bucket.pop(store.bucket, store.id, store.field, options)

  @doc """
  Removes and returns up to `count` elements; see `Hoarddb.Bucket.pop_n/5`.

  ```elixir
  {:ok, elements} = Hoarddb.Store.pop_n(purchases, 10)
  ```
  """
  def pop_n(%__MODULE__{} = store, count, options \\ []),
    do: Bucket.pop_n(store.bucket, store.id, store.field, count, options)

  @doc """
  Returns up to `count` elements without removing them; see `Hoarddb.Bucket.peek/5`.

  ```elixir
  {:ok, page} = Hoarddb.Store.peek(purchases, 5)
  ```
  """
  def peek(%__MODULE__{} = store, count, options \\ []),
    do: Bucket.peek(store.bucket, store.id, store.field, count, options)

  @doc """
  Stores an element under a key in a hash or btree field; see `Hoarddb.Bucket.put/6`.

  ```elixir
  {:ok, _} = Hoarddb.Store.put(friends, "bob", since: Hoarddb.Bson.Value.int32(2020))
  ```
  """
  def put(%__MODULE__{} = store, key, element, options \\ []),
    do: Bucket.put(store.bucket, store.id, store.field, key, element, options)

  @doc """
  Stores `{key, element}` entries, all or none; see `Hoarddb.Bucket.put_many/5`.

  ```elixir
  {:ok, _} = Hoarddb.Store.put_many(friends, [{"bob", []}])
  ```
  """
  def put_many(%__MODULE__{} = store, entries, options \\ []),
    do: Bucket.put_many(store.bucket, store.id, store.field, entries, options)

  @doc """
  Reads the element under `key`, or `{:ok, nil}`; see `Hoarddb.Bucket.store_get/5`.

  ```elixir
  {:ok, bob} = Hoarddb.Store.get(friends, "bob")
  ```
  """
  def get(%__MODULE__{} = store, key, options \\ []),
    do: Bucket.store_get(store.bucket, store.id, store.field, key, options)

  @doc """
  Removes and returns the element under `key`; see `Hoarddb.Bucket.take/5`.

  ```elixir
  {:ok, bob} = Hoarddb.Store.take(friends, "bob")
  ```
  """
  def take(%__MODULE__{} = store, key, options \\ []),
    do: Bucket.take(store.bucket, store.id, store.field, key, options)

  @doc """
  Adds to the numbers of the element under `key`; see `Hoarddb.Bucket.inc/6`.

  ```elixir
  {:ok, _} = Hoarddb.Store.inc(recipes, "pasta", views: Hoarddb.Bson.Value.int32(1))
  ```
  """
  def inc(%__MODULE__{} = store, key, increments, options \\ []),
    do: Bucket.inc(store.bucket, store.id, store.field, key, increments, options)

  @doc """
  Is `inc/4` that also returns the element after the add; see `Hoarddb.Bucket.inc_after/6`.

  ```elixir
  {:ok, %Hoarddb.IncResult{element: now}} = Hoarddb.Store.inc_after(recipes, "pasta", views: Hoarddb.Bson.Value.int32(1))
  ```
  """
  def inc_after(%__MODULE__{} = store, key, increments, options \\ []),
    do: Bucket.inc_after(store.bucket, store.id, store.field, key, increments, options)

  @doc """
  Reads one page of the store; see `Hoarddb.Bucket.store_list/4`.

  ```elixir
  {:ok, page} = Hoarddb.Store.list(purchases, limit: 50)
  ```
  """
  def list(%__MODULE__{} = store, options \\ []),
    do: Bucket.store_list(store.bucket, store.id, store.field, options)

  @doc """
  The number of elements in the store; see `Hoarddb.Bucket.store_count/4`.

  ```elixir
  {:ok, 7} = Hoarddb.Store.count(purchases)
  ```
  """
  def count(%__MODULE__{} = store, options \\ []),
    do: Bucket.store_count(store.bucket, store.id, store.field, options)

  bang(:push, 2)
  bang(:push_many, 2)
  bang(:push_heap, 4)
  bang(:push_heap_many, 2)
  bang(:pop, 1)
  bang(:pop_n, 2)
  bang(:peek, 2)
  bang(:put, 3)
  bang(:put_many, 2)
  bang(:get, 2)
  bang(:take, 2)
  bang(:inc, 3)
  bang(:inc_after, 3)
  bang(:list, 1)
  bang(:count, 1)
end
