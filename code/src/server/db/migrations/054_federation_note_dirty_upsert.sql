DROP TRIGGER fed_notes_i;
DROP TRIGGER fed_notes_u;
DROP TRIGGER fed_notes_d;

CREATE TRIGGER fed_notes_i AFTER INSERT ON notes
WHEN (SELECT value FROM fed_state WHERE key = 'applying') = '0'
  AND NEW.scope = 'project' AND NEW.project_id IN (SELECT id FROM fed_live)
BEGIN
  INSERT INTO fed_dirty (table_name, row_id, op, project_id)
  VALUES ('notes', NEW.id, 'put', NEW.project_id)
  ON CONFLICT(table_name, row_id) DO UPDATE SET op = excluded.op, project_id = excluded.project_id;
END;

CREATE TRIGGER fed_notes_u AFTER UPDATE ON notes
WHEN (SELECT value FROM fed_state WHERE key = 'applying') = '0'
  AND NEW.scope = 'project' AND NEW.project_id IN (SELECT id FROM fed_live)
BEGIN
  INSERT INTO fed_dirty (table_name, row_id, op, project_id)
  VALUES ('notes', NEW.id, 'put', NEW.project_id)
  ON CONFLICT(table_name, row_id) DO UPDATE SET op = excluded.op, project_id = excluded.project_id;
END;

CREATE TRIGGER fed_notes_d AFTER DELETE ON notes
WHEN (SELECT value FROM fed_state WHERE key = 'applying') = '0'
  AND OLD.scope = 'project' AND OLD.project_id IN (SELECT id FROM fed_live)
BEGIN
  INSERT INTO fed_dirty (table_name, row_id, op, project_id)
  VALUES ('notes', OLD.id, 'del', OLD.project_id)
  ON CONFLICT(table_name, row_id) DO UPDATE SET op = excluded.op, project_id = excluded.project_id;
END;
