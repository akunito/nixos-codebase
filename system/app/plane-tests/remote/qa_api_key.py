# Dev only (qa-api-key.sh refuses prod): mint or revoke a short-lived API key for a QA user, for tests that call
# the app API with X-Api-Key (APLANE-65: the inventory MCP's tools). Every key carries the label below, so
# revoke removes exactly what this script made. Env: PT_ACTION=mint|revoke, PT_USER=<qa username>.
import os
from datetime import timedelta

from django.utils import timezone
from plane.db.models import APIToken, User

LABEL = "plane-tests-qa-key"
action, username = os.environ["PT_ACTION"], os.environ.get("PT_USER", "")
if action == "mint":
    if not username.startswith("qa-"):
        raise SystemExit("FATAL only qa-* users")
    user = User.objects.get(username=username)
    token = APIToken.objects.create(
        user=user, label=LABEL, description="plane-tests; revoked at the end of the run",
        expired_at=timezone.now() + timedelta(minutes=30),
    )
    print(f"KEY {token.token}")
elif action == "revoke":
    # Inactive and expired as well as soft-deleted: authentication filters on all three (app and api
    # APIKeyAuthentication; the default manager hides soft-deleted rows), so any one disables the key, and a row
    # a failed run left behind is caught too. The fork's delete() returns no (count, …) tuple.
    # all_objects: a row a failed run left soft-deleted is still revoked.
    n = APIToken.all_objects.filter(label=LABEL, is_active=True).update(is_active=False, expired_at=timezone.now())
    APIToken.objects.filter(label=LABEL).delete()
    print(f"OK revoked {n}")
else:
    raise SystemExit("FATAL action")
