import { expect, signIn, test } from "./fixtures";

test("onboarding wizard shows all 5 server platforms before login and generates pairing code after admin login", async ({
  page,
  stack,
}) => {
  await page.goto("/#/onboarding");
  await expect(page.getByRole("heading", { name: "Harness setup wizard" })).toBeVisible();
  await page.getByRole("button", { name: "Continue" }).click();

  for (const label of [
    "macOS Service (launchd)",
    "Linux Service (systemd)",
    "Windows Service (PowerShell)",
    "Android APK (Control-Plane Hub)",
    "iOS App (Remote Setup + Foreground Hub)",
  ]) {
    await page.getByRole("button", { name: new RegExp(label.replace(/[()+]/g, "\\$&")) }).click();
  }
  await expect(page.getByText(/iOS suspends background TCP servers/i)).toBeVisible();

  await signIn(page, stack, { email: "admin-onb@example.com", name: "Admin", admin: true });
  stack.expireStepUp();

  await page.goto("/#/onboarding");
  await page.getByRole("button", { name: /Connect \/ pair clients/i }).click();
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByRole("button", { name: "Generate mobile pairing code" }).click();
  const prompt = page.getByRole("dialog", { name: "Confirm it's you" });
  await prompt.getByRole("button", { name: "Use passkey" }).click();
  await expect(page.getByText(/Pairing code ready/)).toBeVisible();
  await expect(page.getByText(/harness:\/\/pair\?origin=/)).toBeVisible();
});
