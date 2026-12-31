ALTER TABLE private_git_owners ADD COLUMN storage_mode TEXT NOT NULL DEFAULT 'legacy'
  CHECK (storage_mode IN ('legacy', 'linux-srt-v1'));

CREATE TRIGGER private_git_owner_storage_mode_immutable
BEFORE UPDATE OF owner_id, storage_mode ON private_git_owners
BEGIN
  SELECT CASE
    WHEN OLD.owner_id IS NOT NEW.owner_id THEN RAISE(ABORT, 'checkout owner ID is immutable')
    WHEN OLD.storage_mode IS NOT NEW.storage_mode THEN RAISE(ABORT, 'checkout owner storage mode is immutable')
  END;
END;

CREATE TRIGGER private_git_owner_storage_mode_immutable_on_insert
BEFORE INSERT ON private_git_owners
WHEN EXISTS (
  SELECT 1 FROM private_git_owners
  WHERE owner_id = NEW.owner_id AND storage_mode != NEW.storage_mode
)
BEGIN
  SELECT RAISE(ABORT, 'checkout owner storage mode is immutable');
END;
