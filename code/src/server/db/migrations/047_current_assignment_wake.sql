ALTER TABLE wakeups ADD COLUMN assignment_current INTEGER NOT NULL DEFAULT 0 CHECK (assignment_current IN (0, 1));
CREATE INDEX wakeups_current_assignment ON wakeups (task_id) WHERE assignment_current = 1;

CREATE TRIGGER wakeups_invalidate_changed_assignment AFTER UPDATE OF assignee_id ON tasks
WHEN OLD.assignee_id IS NOT NEW.assignee_id
BEGIN
  UPDATE wakeups SET assignment_current = 0 WHERE task_id = NEW.id AND assignment_current = 1;
END;

CREATE TRIGGER wakeups_record_current_assignment AFTER INSERT ON wakeups
WHEN NEW.reason = 'assignment' AND NEW.status IN ('pending', 'skipped')
  AND EXISTS (SELECT 1 FROM tasks WHERE id = NEW.task_id AND assignee_id = NEW.member_id)
BEGIN
  UPDATE wakeups SET assignment_current = 0 WHERE task_id = NEW.task_id AND assignment_current = 1;
  UPDATE wakeups SET assignment_current = 1 WHERE id = NEW.id AND NEW.status = 'pending';
END;
