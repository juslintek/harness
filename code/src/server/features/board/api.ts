import type { Database } from "bun:sqlite";
import { onMemberRemoved } from "../orgs/api";
import { checkout, moveTask, moveTaskWithChange, release, releaseHeldBy } from "./moves";
import { checkoutTask, releaseTask, setRemoteTasks } from "./remote";
import {
  addComment,
  addDependency,
  BoardError,
  createTask,
  createTaskWithChange,
  emit,
  getComment,
  getTask,
  getTaskByNumber,
  listDeps,
  listTasks,
  onTaskChange,
  removeDependency,
  taskDetail,
  taskEditHash,
  updateTask,
  updateTaskWithChange,
} from "./repo";

export type { MoveResult } from "./moves";
export type { RemoteTasks } from "./remote";
export type { TaskChange, TaskPatch } from "./repo";

export {
  addComment,
  addDependency,
  BoardError,
  checkout,
  checkoutTask,
  createTask,
  createTaskWithChange,
  emit as emitTaskChange,
  getComment,
  getTask,
  getTaskByNumber,
  listDeps,
  listTasks,
  moveTask,
  moveTaskWithChange,
  onTaskChange,
  release,
  releaseHeldBy,
  releaseTask,
  removeDependency,
  setRemoteTasks,
  taskDetail,
  taskEditHash,
  updateTask,
  updateTaskWithChange,
};

// The FK already nulls holder_id when the member row is deleted, which leaves a stale
// checked_out_at behind that no longer has a holder; clear both here.
export function releaseAllFor(db: Database, memberId: string): void {
  db.query(
    "UPDATE tasks SET holder_id = NULL, checked_out_at = NULL, updated_at = ? WHERE holder_id = ?",
  ).run(Date.now(), memberId);
  db.query(
    "UPDATE tasks SET checked_out_at = NULL WHERE holder_id IS NULL AND checked_out_at IS NOT NULL",
  ).run();
}

let wired = false;

// The listener gets the db from the event, so one subscription serves every database.
export function wireBoard(_db: Database): void {
  if (wired) return;
  wired = true;
  onMemberRemoved((db, member) => releaseAllFor(db, member.id));
}
