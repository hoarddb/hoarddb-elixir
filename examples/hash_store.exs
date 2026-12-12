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

# A hashStore: elements by key, read, taken and listed.
#
#   mix run examples/hash_store.exs
#
# Needs the bucket User from the README quickstart. Reads HOARDDB_ADDRESS, HOARDDB_USER,
# HOARDDB_PASSWORD and HOARDDB_FINGERPRINT (and HOARDDB_DATABASE, default app) and stops with a
# message naming any that is missing.
Code.require_file("support/example.exs", __DIR__)
alias HoarddbExample, as: Ex

client = Ex.connect()
users = Ex.users(client)
id = Ex.unique("hash")
Ex.ok!(Hoarddb.Bucket.insert(users, id, Name: Ex.string("Hash")), "insert")

Ex.ok!(Hoarddb.Bucket.put(users, id, "Friends", "grace", Ex.item("Grace")), "put")

Ex.ok!(
  Hoarddb.Bucket.put_many(users, id, "Friends", [
    {"alan", Ex.item("Alan")},
    {"edsger", Ex.item("Edsger")}
  ]),
  "put_many"
)

grace = Ex.ok!(Hoarddb.Bucket.store_get(users, id, "Friends", "grace"), "get")
Ex.say("get grace: #{Ex.field(grace, "Text")}")
Ex.say("count: #{Ex.ok!(Hoarddb.Bucket.store_count(users, id, "Friends"), "count")}")

page = Ex.ok!(Hoarddb.Bucket.store_list(users, id, "Friends"), "list")
Ex.say("list keys: #{inspect(Enum.sort(page.keys))}")

taken = Ex.ok!(Hoarddb.Bucket.take(users, id, "Friends", "alan"), "take")
Ex.say("take alan: #{Ex.field(taken, "Text")}")

Ex.say(
  "get alan after take: #{inspect(Ex.ok!(Hoarddb.Bucket.store_get(users, id, "Friends", "alan"), "get"))}"
)

Ex.ok!(Hoarddb.Bucket.delete(users, id), "delete")
Hoarddb.close(client)
