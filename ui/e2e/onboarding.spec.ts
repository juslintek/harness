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
    "Windows (WSL2)",
    "Android APK (Control-Plane Hub)",
    "iOS App (Remote Setup + Foreground Hub)",
  ]) {
    await page.getByRole("button", { name: new RegExp(label.replace(/[()+]/g, "\\$&")) }).click();
  }
  for (const width of [1280, 375]) {
    await page.setViewportSize({ width, height: 900 });
    const command = page.locator(".code-block").first();
    const text = await command.locator("pre").boundingBox();
    const copy = await command.getByRole("button").boundingBox();
    if (!text || !copy) throw new Error("Missing command or copy button");
    expect(text.x + text.width <= copy.x || text.y + text.height <= copy.y).toBe(true);
    expect(copy.x + copy.width).toBeLessThanOrEqual(width);
  }
  await page.setViewportSize({ width: 1280, height: 900 });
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
