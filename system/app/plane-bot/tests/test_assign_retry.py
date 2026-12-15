"""
/assign survives a stale assignee that Plane now refuses.

Plane used to drop an assignee who is no longer an active project member and answer 200; it now
refuses the whole write with a 400 naming the ids. `/assign` is a read-modify-write of the
mirror's assignee list, so one member who left poisons every later assign on that work item —
and the external API's members endpoint still lists them, so the mirror cannot filter them out
on its own. The bot retries once without exactly the ids the error names.
"""

import unittest

from helpers import HOME, PID, TG_DIEGO, UID, World
from plane_bot import Bot, PlaneError

STALE = "3f2a6c21-9b4e-4f21-8a7c-1d0e5b7a9c44"  # a member who left, still on the work item


class DropRejectedAssignees(unittest.TestCase):
    def call(self, body, status=400, text=f"Assignees [UUID('{STALE}')] are not active members of this project", require=None):
        return Bot._drop_rejected_assignees(body, PlaneError(status, text), require)

    def test_drops_the_id_the_error_names(self):
        self.assertEqual(self.call({"assignees": [STALE, UID["aga"]]}), {"assignees": [UID["aga"]]})

    def test_case_insensitive(self):
        upper = STALE.upper()
        self.assertEqual(self.call({"assignees": [upper]}), {"assignees": []})

    def test_keeps_other_fields(self):
        out = self.call({"assignees": [STALE], "priority": "high"})
        self.assertEqual(out, {"assignees": [], "priority": "high"})

    def test_refuses_when_the_person_being_assigned_is_the_rejected_one(self):
        # retrying would silently do nothing; the user must be told instead
        self.assertIsNone(self.call({"assignees": [STALE]}, require={STALE}))

    def test_ignores_writes_without_assignees(self):
        self.assertIsNone(self.call({"priority": "high"}))

    def test_ignores_other_statuses(self):
        self.assertIsNone(self.call({"assignees": [STALE]}, status=403))

    def test_ignores_a_400_that_names_no_id(self):
        self.assertIsNone(self.call({"assignees": [STALE]}, text="Something else went wrong"))


class AssignRetriesOnce(unittest.TestCase):
    def setUp(self):
        self.w = World()
        # the work item carries a member who has since left
        row = self.w.mirror.item_by_identifier("HOME-3")
        item = dict(row)
        item["assignees"] = [STALE]
        self.w.mirror.upsert_item({"id": item["id"], "project": PID["HOME"], "sequence_id": item["seq"],
                                   "name": item["name"], "state": item["state"], "priority": item["priority"],
                                   "assignees": [STALE], "target_date": item["target_date"],
                                   "updated_at": item["updated_at"], "created_at": item["created_at"],
                                   "external_source": None})

    def test_assign_succeeds_without_the_stale_member(self):
        rejections = []

        class Rejecting:
            """Refuses the first write that carries the stale id, like the real API."""

            def __init__(self, inner):
                self.inner = inner

            def update_work_item(self, pid, iid, body):
                if STALE in (body.get("assignees") or []):
                    rejections.append(body)
                    raise PlaneError(400, f"Assignees [UUID('{STALE}')] are not active members of this project")
                return self.inner.update_work_item(pid, iid, body)

            def __getattr__(self, name):
                return getattr(self.inner, name)

        inner_factory = self.w.bot.plane_factory
        self.w.bot.plane_factory = lambda token: Rejecting(inner_factory(token))

        out = self.w.say(HOME, "5", "/assign HOME-3 aga", TG_DIEGO)

        self.assertEqual(len(rejections), 1)  # tried once with the stale id, then retried
        _, _, body = self.w.planes[-1].updated[-1]
        self.assertEqual(body, {"assignees": [UID["aga"]]})
        self.assertIn("HOME-3", out)
        self.assertEqual(self.w.mirror.item("i-HOME-3")["assignees"], [UID["aga"]])
        # the retry replaces the whole list, so it really unassigned the stale member: say so
        self.assertIn("dropped 1 assignee", out)


if __name__ == "__main__":
    unittest.main()
