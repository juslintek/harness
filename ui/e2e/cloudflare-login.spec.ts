import { expect, signIn, test } from "./fixtures";

test("instance admin can configure Cloudflare Access SSO and see SSO buttons on login page", async ({
  page,
  stack,
}) => {
  await signIn(page, stack, { email: "cf-admin@example.com", name: "CF Admin", admin: true });
  stack.expireStepUp();

  await page.goto("/#/integrations");
  await expect(page.getByText("Cloudflare Access & SSO")).toBeVisible();

  await page.getByLabel("Team domain").fill("example-team.cloudflareaccess.com");
  await page.getByLabel("Application Audience (AUD)").fill("cf-aud-e2e-tag-123");
  await page.getByRole("button", { name: "Save Cloudflare Access" }).click();

  const prompt = page.getByRole("dialog", { name: "Confirm it's you" });
  await prompt.getByRole("button", { name: "Use passkey" }).click();

  await expect(page.getByText("Cloudflare Access saved")).toBeVisible();

  await page.getByRole("button", { name: "Cloudflare Access (OIDC) preset" }).click();
  await expect(page.getByLabel("Provider name")).toHaveValue("Cloudflare Access OIDC");
  await expect(page.getByLabel("Issuer URL")).toHaveValue(
    "https://example-team.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client-id>",
  );
  await page
    .getByLabel("Issuer URL")
    .fill("https://example-team.cloudflareaccess.com/cdn-cgi/access/sso/oidc/e2e-client");
  await page.getByLabel("Client ID").fill("e2e-client");
  await page.getByRole("button", { name: "Add OIDC provider" }).click();
  await expect(page.getByText("OIDC provider added")).toBeVisible();

  await page.context().clearCookies();
  await page.goto("/#/login");
  await expect(page.getByRole("button", { name: "Sign in with Cloudflare" })).toBeVisible();
  const oidcLink = page.getByRole("link", { name: "Sign in with Cloudflare Access OIDC" });
  await expect(oidcLink).toBeVisible();
  await expect(oidcLink).toHaveAttribute("href", /\/api\/auth\/oidc\/.+\/start$/);

  await page.goto("/#/login");
  await page.getByRole("button", { name: "Sign in with a passkey" }).click();
  await expect(page).toHaveURL(/#\/$/);
  await page.goto("/#/integrations");
  await page.getByRole("button", { name: "Load saved config" }).click();
  await prompt.getByRole("button", { name: "Use passkey" }).click();
  await expect(page.getByLabel("Application Audience (AUD)")).toHaveValue("cf-aud-e2e-tag-123");

  await page.getByRole("button", { name: "Disable Cloudflare Access" }).click();
  await page
    .getByRole("dialog", { name: "Remove Cloudflare Access configuration?" })
    .getByRole("button", { name: "Remove config" })
    .click();
  await expect(page.getByText("Cloudflare Access removed")).toBeVisible();

  await page.context().clearCookies();
  await page.goto("/#/login");
  await expect(page.getByRole("button", { name: "Sign in with Cloudflare" })).toHaveCount(0);
});
