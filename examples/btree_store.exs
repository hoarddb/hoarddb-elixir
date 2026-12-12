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

# A btreeStore: elements in key order, and counters changed in place.
#
#   mix run examples/btree_store.exs
#
# Needs the bucket User from the README quickstart. Reads HOARDDB_ADDRESS, HOARDDB_USER,
# HOARDDB_PASSWORD and HOARDDB_FINGERPRINT (and HOARDDB_DATABASE, default app) and stops with a
# message naming any that is missing.
Code.require_file("support/example.exs", __DIR__)
alias HoarddbExample, as: Ex

client = Ex.connect()
users = Ex.users(client)
id = Ex.unique("btree")
Ex.ok!(Hoarddb.Bucket.insert(users, id, Name: Ex.string("Btree")), "insert")

Ex.ok!(
  Hoarddb.Bucket.put_many(users, id, "Recipes", [
    {"pasta", Ex.item("Pasta")},
    {"bread", Ex.item("Bread")},
    {"soup", Ex.item("Soup")}
  ]),
  "put_many"
)

page = Ex.ok!(Hoarddb.Bucket.store_list(users, id, "Recipes"), "list")
Ex.say("keys in order: #{inspect(page.keys)}")

# A counter lives in an element as a number; inc adds to it where it sits.
Ex.ok!(Hoarddb.Bucket.put(users, id, "Recipes", "visits", Cooked: Ex.int(1)), "put counter")
Ex.ok!(Hoarddb.Bucket.inc(users, id, "Recipes", "visits", Cooked: Ex.int(2)), "inc")

now =
  Ex.ok!(Hoarddb.Bucket.inc_after(users, id, "Recipes", "visits", Cooked: Ex.int(3)), "inc_after")

Ex.say("Cooked after 1 + 2 + 3: #{Ex.field(now.element, "Cooked")}")

Ex.ok!(Hoarddb.Bucket.delete(users, id), "delete")
Hoarddb.close(client)
