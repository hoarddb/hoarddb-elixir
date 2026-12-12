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

# Queues: a fifoStore (oldest out first) and a lifoStore (newest out first).
#
#   mix run examples/queues.exs
#
# Needs the bucket User from the README quickstart. Reads HOARDDB_ADDRESS, HOARDDB_USER,
# HOARDDB_PASSWORD and HOARDDB_FINGERPRINT (and HOARDDB_DATABASE, default app) and stops with a
# message naming any that is missing.
Code.require_file("support/example.exs", __DIR__)
alias HoarddbExample, as: Ex

client = Ex.connect()
users = Ex.users(client)
id = Ex.unique("queues")
Ex.ok!(Hoarddb.Bucket.insert(users, id, Name: Ex.string("Queues")), "insert")

# fifoStore: the document's own queue of purchases. push appends, pop takes the oldest.
Ex.ok!(Hoarddb.Bucket.push(users, id, "Purchases", Ex.item("coffee")), "push")

Ex.ok!(
  Hoarddb.Bucket.push_many(users, id, "Purchases", [Ex.item("tea"), Ex.item("cake")]),
  "push_many"
)

peeked = Ex.ok!(Hoarddb.Bucket.peek(users, id, "Purchases", 3), "peek")
Ex.say("fifo peek: #{inspect(Ex.texts(peeked.elements))}")

Ex.say(
  "fifo pop: #{inspect(Ex.texts([Ex.ok!(Hoarddb.Bucket.pop(users, id, "Purchases"), "pop")]))}"
)

Ex.say(
  "fifo pop_n 2: #{inspect(Ex.texts(Ex.ok!(Hoarddb.Bucket.pop_n(users, id, "Purchases", 2), "pop_n")))}"
)

Ex.say(
  "fifo pop when empty: #{inspect(Ex.ok!(Hoarddb.Bucket.pop(users, id, "Purchases"), "pop empty"))}"
)

# lifoStore through a Store handle, which fixes the document and the field once.
photos = Hoarddb.Bucket.store(users, id, "Photos")
Ex.ok!(Hoarddb.Store.push(photos, Ex.item("first.jpg")), "store push")
Ex.ok!(Hoarddb.Store.push(photos, Ex.item("second.jpg")), "store push")
Ex.say("lifo count: #{Ex.ok!(Hoarddb.Store.count(photos), "count")}")
Ex.say("lifo pop: #{inspect(Ex.texts([Ex.ok!(Hoarddb.Store.pop(photos), "store pop")]))}")

Ex.ok!(Hoarddb.Bucket.delete(users, id), "delete")
Hoarddb.close(client)
