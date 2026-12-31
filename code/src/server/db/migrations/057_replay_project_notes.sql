DELETE FROM fed_pending_copy;
DELETE FROM fed_state WHERE key GLOB 'cursor:board-v1:*';
