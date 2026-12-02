-- 016_playtest_reopen.sql
--
-- Lets a studio undo a status change made by mistake.
--
-- Until now a playtest could only move forward (draft -> recruiting ->
-- in progress -> review -> completed, or closed), so picking "In review" or
-- "Closed" too early stopped applications for good, even with days left
-- before the closing date.
--
-- Now, besides the forward moves:
--  * back to "recruiting" (reopens applications) from in progress, review,
--    closed or completed, while the closing date is still in the future;
--  * back to "in-progress" (testing continues) from review, closed or
--    completed, at any time.
-- Archived stays final, and a draft is still only published by going to
-- "recruiting". Mirrors playtestStatusOptions() in the frontend's lib/domain.ts.
--
-- Idempotent: replaces one function.

BEGIN;

CREATE OR REPLACE FUNCTION grogu_playtest_set_status(
  p_user_id integer, p_playtest_id integer, p_status text
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  p          playtests;
  v_studio   integer;
  v_forward  boolean;
  v_back     boolean;
  v_previous text;
BEGIN
  PERFORM grogu_require_role(p_user_id, 'developer');
  v_studio := grogu_studio_id(p_user_id);

  SELECT * INTO p FROM playtests WHERE id = p_playtest_id AND studio_id = v_studio FOR UPDATE;
  IF p.id IS NULL THEN
    RAISE EXCEPTION 'Playtest not found.' USING ERRCODE = 'GR001';
  END IF;

  IF p_status = p.status THEN
    RETURN grogu_playtest_view(p, p_user_id);
  END IF;

  v_forward := CASE p.status
                 WHEN 'draft'       THEN p_status = 'recruiting'
                 WHEN 'recruiting'  THEN p_status IN ('in-progress', 'closed')
                 WHEN 'in-progress' THEN p_status IN ('review', 'closed')
                 WHEN 'review'      THEN p_status IN ('completed', 'closed')
                 WHEN 'completed'   THEN p_status = 'archived'
                 WHEN 'closed'      THEN p_status = 'archived'
                 ELSE false
               END;

  v_back := CASE
              WHEN p_status = 'recruiting'  THEN p.status IN ('in-progress', 'review', 'closed', 'completed')
              WHEN p_status = 'in-progress' THEN p.status IN ('review', 'closed', 'completed')
              ELSE false
            END;

  IF NOT (v_forward OR v_back) THEN
    RAISE EXCEPTION 'A % playtest cannot move to %.', p.status, p_status USING ERRCODE = 'GR003';
  END IF;

  IF v_back AND p_status = 'recruiting' AND p.closes_at IS NOT NULL AND p.closes_at <= now() THEN
    RAISE EXCEPTION 'Applications closed on %, so this playtest can''t take applications again. Move it to In progress to keep testing.',
      to_char(p.closes_at AT TIME ZONE 'Asia/Kolkata', 'DD Mon YYYY') USING ERRCODE = 'GR003';
  END IF;

  v_previous := p.status;
  UPDATE playtests SET status = p_status WHERE id = p.id RETURNING * INTO p;

  IF p_status = 'recruiting' THEN
    PERFORM grogu_notify(
      p_user_id, 'playtest-published',
      CASE WHEN v_previous = 'draft' THEN p.title || ' is live'
           ELSE p.title || ' is open for applications again' END,
      'Your playtest is visible on Discover and open for applications.',
      '/developer/playtests/' || p.id);
  END IF;

  RETURN grogu_playtest_view(p, p_user_id);
END;
$$;

COMMIT;
