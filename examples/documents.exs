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

# Documents: insert, get, update, list, count and delete.
#
#   mix run examples/documents.exs
#
# Needs the bucket User from the README quickstart. Reads HOARDDB_ADDRESS, HOARDDB_USER,
# HOARDDB_PASSWORD and HOARDDB_FINGERPRINT (and HOARDDB_DATABASE, default app) and stops with a
# message naming any that is missing.
Code.require_file("support/example.exs", __DIR__)
alias HoarddbExample, as: Ex

client = Ex.connect()
users = Ex.users(client)
id = Ex.unique("ada")

result =
  Ex.ok!(Hoarddb.Bucket.insert(users, id, Name: Ex.string("Ada"), Age: Ex.int(36)), "insert")

Ex.say("insert #{id}: #{result.outcome}")

ada = Ex.ok!(Hoarddb.Bucket.get(users, id), "get")
Ex.say("get #{id}: Name=#{Ex.field(ada, "Name")} Age=#{Ex.field(ada, "Age")}")

Ex.ok!(Hoarddb.Bucket.update(users, id, set: [Age: Ex.int(37)]), "update")
ada = Ex.ok!(Hoarddb.Bucket.get(users, id), "get after update")
Ex.say("update #{id}: Age is now #{Ex.field(ada, "Age")}")

# A list answers only for the member this client is connected to: a document that lives on
# another member of the ring is not in it, so it may not show the document made above.
# count asks every member and is exact.
page = Ex.ok!(Hoarddb.Bucket.list(users, limit: 100), "list")

Ex.say(
  "list on this member: #{length(page.entries)} document(s) on the first page, more: #{page.more}"
)

total = Ex.ok!(Hoarddb.Bucket.count(users), "count")
Ex.say("count across the ring: #{total} document(s)")

result = Ex.ok!(Hoarddb.Bucket.delete(users, id), "delete")
Ex.say("delete #{id}: #{result.outcome}")

gone = Ex.ok!(Hoarddb.Bucket.get(users, id), "get after delete")
Ex.say("get #{id} after delete: #{inspect(gone)}")

Hoarddb.close(client)
