CREATE TABLE fed_copy_task_state (
  task_id TEXT NOT NULL PRIMARY KEY REFERENCES tasks(id) ON DELETE CASCADE,
  home_hlc TEXT NOT NULL
) STRICT;

INSERT INTO fed_copy_task_state (task_id, home_hlc)
SELECT t.id, t.hlc
FROM tasks t JOIN projects p ON p.id = t.project_id
WHERE p.home_instance = p.origin_instance AND p.home_instance = t.origin_instance
  AND p.home_instance <> '' AND t.hlc IS NOT NULL;
