-- Undoing a status change: reopening applications before the closing date. Rolls back.
BEGIN;

CREATE FUNCTION pg_temp.assert(cond boolean, msg text) RETURNS void
  LANGUAGE plpgsql AS $$ BEGIN IF cond IS NOT TRUE THEN RAISE EXCEPTION 'FAIL: %', msg; END IF; END $$;

DO $t$
DECLARE
  dev_id integer;
  t1     integer;
  pt_id  integer;
  res    jsonb;
BEGIN
  dev_id := (grogu_signup('{"role":"developer","name":"Reopen Dev","email":"reopen@test.invalid","password":"secret123","studioName":"Reopen"}') ->> 'id')::int;
  t1     := (grogu_signup('{"role":"tester","name":"Reopen Tester","email":"reopent@test.invalid","password":"secret123"}') ->> 'id')::int;
  pt_id := (grogu_playtest_save(dev_id, NULL, jsonb_build_object(
              'gameId', (grogu_game_save(dev_id, NULL, '{"title":"Reopen Game"}') ->> 'id')::int,
              'title', 'Reopen test', 'maxTesters', 5, 'publish', true,
              'closesAt', to_char(now() + interval '5 days', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
              'tasks', '[{"title":"Play","type":"objective","required":true}]'::jsonb)) ->> 'id')::int;

  -- Moved to review by mistake: applications stop...
  PERFORM grogu_playtest_set_status(dev_id, pt_id, 'in-progress');
  PERFORM grogu_playtest_set_status(dev_id, pt_id, 'review');
  BEGIN
    PERFORM grogu_application_create(t1, pt_id, '{"agreedToTerms":true}');
    RAISE EXCEPTION 'FAIL: applied while in review';
  EXCEPTION WHEN SQLSTATE 'GR003' THEN NULL; END;

  -- ...and reopening brings them back while the closing date is ahead.
  res := grogu_playtest_set_status(dev_id, pt_id, 'recruiting');
  PERFORM pg_temp.assert(res ->> 'status' = 'recruiting', 'review can go back to recruiting before the closing date');
  PERFORM grogu_application_create(t1, pt_id, '{"agreedToTerms":true}');
  PERFORM pg_temp.assert(EXISTS (SELECT 1 FROM notifications WHERE user_id = dev_id AND title LIKE '%open for applications again'),
                         'the studio is told it reopened');

  -- Closed by mistake: reopen too.
  PERFORM grogu_playtest_set_status(dev_id, pt_id, 'closed');
  PERFORM pg_temp.assert(grogu_playtest_set_status(dev_id, pt_id, 'recruiting') ->> 'status' = 'recruiting', 'closed can reopen');

  -- Same status is a no-op, not an error.
  PERFORM pg_temp.assert(grogu_playtest_set_status(dev_id, pt_id, 'recruiting') ->> 'status' = 'recruiting', 'same status is accepted');

  -- After the closing date: no reopening applications, but testing can resume.
  UPDATE playtests SET closes_at = now() - interval '1 day' WHERE id = pt_id;
  PERFORM grogu_playtest_set_status(dev_id, pt_id, 'closed');
  BEGIN
    PERFORM grogu_playtest_set_status(dev_id, pt_id, 'recruiting');
    RAISE EXCEPTION 'FAIL: reopened after the closing date';
  EXCEPTION WHEN SQLSTATE 'GR003' THEN NULL; END;
  PERFORM pg_temp.assert(grogu_playtest_set_status(dev_id, pt_id, 'in-progress') ->> 'status' = 'in-progress',
                         'closed can go back to in progress after the date');

  -- Archived stays final; drafts can't be un-published.
  PERFORM grogu_playtest_set_status(dev_id, pt_id, 'closed');
  PERFORM grogu_playtest_set_status(dev_id, pt_id, 'archived');
  BEGIN
    PERFORM grogu_playtest_set_status(dev_id, pt_id, 'in-progress');
    RAISE EXCEPTION 'FAIL: an archived playtest moved';
  EXCEPTION WHEN SQLSTATE 'GR003' THEN NULL; END;
  BEGIN
    PERFORM grogu_playtest_set_status(dev_id, pt_id, 'draft');
    RAISE EXCEPTION 'FAIL: moved back to draft';
  EXCEPTION WHEN SQLSTATE 'GR003' THEN NULL; END;
END
$t$;

ROLLBACK;
