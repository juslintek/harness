import { ApiError } from "../../api";

export const unavailableMessage =
  "This authorization request is unavailable. Return to the desktop app and start again.";
export const accountMessage = "Sign in with the account that started this request.";
const stepUpMessage = "Passkey verification did not complete. Try again or deny the request.";
export const completedMessage =
  "The decision was completed, but this browser session could not be verified. No callback was opened.";

export function decisionErrorMessage(error: unknown, unavailable: boolean): string {
  if (unavailable) return unavailableMessage;
  if (error instanceof ApiError && error.status === 401) return stepUpMessage;
  if (error instanceof Error && error.message.startsWith("This browser cannot use passkeys"))
    return "This browser cannot use passkeys for desktop approval. Update the browser.";
  if (error instanceof DOMException && error.name === "NotAllowedError")
    return "Passkey was cancelled. Try again or deny the request.";
  return error instanceof Error ? error.message : String(error);
}
