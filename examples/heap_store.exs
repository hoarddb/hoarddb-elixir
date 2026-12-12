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

# A heapStore: push by priority, pop the highest priority first.
#
#   mix run examples/heap_store.exs
#
# Needs the bucket User from the README quickstart. Reads HOARDDB_ADDRESS, HOARDDB_USER,
# HOARDDB_PASSWORD and HOARDDB_FINGERPRINT (and HOARDDB_DATABASE, default app) and stops with a
# message naming any that is missing.
Code.require_file("support/example.exs", __DIR__)
alias HoarddbExample, as: Ex

client = Ex.connect()
users = Ex.users(client)
id = Ex.unique("heap")
Ex.ok!(Hoarddb.Bucket.insert(users, id, Name: Ex.string("Heap")), "insert")

# The entry id names the element; the integer is its priority (a larger one comes out first).
Ex.ok!(
  Hoarddb.Bucket.push_heap(users, id, "Books", "later", 9, Ex.item("read later")),
  "push_heap"
)

Ex.ok!(
  Hoarddb.Bucket.push_heap_many(users, id, "Books", [
    {"soon", 1, Ex.item("read soon")},
    {"mid", 5, Ex.item("read mid")}
  ]),
  "push_heap_many"
)

peeked = Ex.ok!(Hoarddb.Bucket.peek(users, id, "Books", 3), "peek")
Ex.say("peek: #{inspect(Enum.zip(peeked.keys, peeked.priorities))}")
Ex.say("pop: #{inspect(Ex.texts([Ex.ok!(Hoarddb.Bucket.pop(users, id, "Books"), "pop")]))}")
Ex.say("count: #{Ex.ok!(Hoarddb.Bucket.store_count(users, id, "Books"), "count")}")

Ex.ok!(Hoarddb.Bucket.delete(users, id), "delete")
Hoarddb.close(client)
