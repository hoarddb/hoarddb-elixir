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

# A blobStore: what it answers in this release (its count) and the refusal for the rest.
#
#   mix run examples/blob_store.exs
#
# Needs the bucket User from the README quickstart. Reads HOARDDB_ADDRESS, HOARDDB_USER,
# HOARDDB_PASSWORD and HOARDDB_FINGERPRINT (and HOARDDB_DATABASE, default app) and stops with a
# message naming any that is missing.
Code.require_file("support/example.exs", __DIR__)
alias HoarddbExample, as: Ex

client = Ex.connect()
users = Ex.users(client)
id = Ex.unique("blob")
Ex.ok!(Hoarddb.Bucket.insert(users, id, Name: Ex.string("Blob")), "insert")

Ex.say("count: #{Ex.ok!(Hoarddb.Bucket.store_count(users, id, "Data"), "count")}")

# The element verbs are for the other five store types; the refusal names the fix.
case Hoarddb.Bucket.push(users, id, "Data", Ex.item("bytes")) do
  {:error, error} -> Ex.say("push into a blobStore is refused: #{Exception.message(error)}")
  {:ok, _} -> Ex.say("push into a blobStore was accepted by this server")
end

Ex.ok!(Hoarddb.Bucket.delete(users, id), "delete")
Hoarddb.close(client)
