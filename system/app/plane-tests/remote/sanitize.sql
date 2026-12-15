-- Dev sanitize, part 1 (APLANE-8). Runs on the freshly restored dev database
-- while plane-dev-aio is STOPPED, so no worker can act on prod rows first.
-- Part 2 (workspace deletion, needs Django cascades) is delete_workspaces.py.
BEGIN;

-- Webhooks: prod has the Telegram bot (host.docker.internal:8766, reachable
-- from dev too) and the n8n calendar sync. Delete, not deactivate.
DELETE FROM webhooks;

-- Prod API tokens are plaintext and would authenticate against dev.
DELETE FROM api_tokens;

-- Session data is excluded from the dump; make sure.
DELETE FROM sessions;

-- Email → mailpit (these rows win over env: SKIP_ENV_VAR=1).
UPDATE instance_configurations SET value = 'plane-dev-mailpit' WHERE key = 'EMAIL_HOST';
UPDATE instance_configurations SET value = '1025' WHERE key = 'EMAIL_PORT';
UPDATE instance_configurations SET value = '0' WHERE key IN ('EMAIL_USE_TLS', 'EMAIL_USE_SSL');
UPDATE instance_configurations SET value = '' WHERE key = 'EMAIL_HOST_USER';

-- Dev-only login: password for the QA users (prod stays Pocket-ID-only).
UPDATE instance_configurations SET value = '1' WHERE key = 'ENABLE_EMAIL_PASSWORD';

-- ...which means every cloned prod account would be reachable by password on dev, with the hash
-- it carries from prod. Make those hashes unusable: Django's check_password() is False for any
-- value starting with '!', so the credentials provider's `user.check_password(code)` can never
-- pass (apps/api/plane/authentication/provider/credentials/email.py). is_password_autoset is
-- deliberately left as it is: false keeps ChangePasswordEndpoint demanding an old password that
-- can never match, so a dev session cannot mint a password either. The QA users are seeded after
-- this script (seed_qa.py) and are excluded so a re-run does not lock them out.
-- Matters because dev carries prod's cloned user UUIDs; it mattered most while dev and prod also
-- shared SECRET_KEY, which they no longer do (APLANE-27, asserted by S14 in l3_00_dev_safety.sh).
UPDATE users SET password = '!' || md5(random()::text || id::text)
WHERE email NOT LIKE '%@plane-tests.invalid';

DO $$
BEGIN
  IF (SELECT count(*) FROM webhooks) <> 0 THEN RAISE EXCEPTION 'webhooks not empty'; END IF;
  IF (SELECT count(*) FROM api_tokens) <> 0 THEN RAISE EXCEPTION 'api_tokens not empty'; END IF;
  IF (SELECT count(*) FROM instance_configurations WHERE key = 'EMAIL_HOST' AND value = 'plane-dev-mailpit') <> 1
    THEN RAISE EXCEPTION 'EMAIL_HOST row not set'; END IF;
  IF (SELECT count(*) FROM instance_configurations WHERE key = 'ENABLE_EMAIL_PASSWORD' AND value = '1') <> 1
    THEN RAISE EXCEPTION 'ENABLE_EMAIL_PASSWORD row not set'; END IF;
  IF (SELECT count(*) FROM users WHERE email NOT LIKE '%@plane-tests.invalid' AND password NOT LIKE '!%') <> 0
    THEN RAISE EXCEPTION 'cloned users still carry a usable password'; END IF;
END $$;

COMMIT;
