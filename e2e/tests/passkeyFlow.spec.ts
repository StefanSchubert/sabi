/*
 * <!--
 *   - Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 *   - See project LICENSE file for the detailed terms and conditions.
 *   -->
 */

/**
 * E2E-Tests: Passkey (WebAuthn) als zusätzliche Login-Methode
 *
 * Der Passkey koexistiert mit Passwort + Google OIDC. Pro User: ein Passkey,
 * jederzeit entfernbar ("keinen Passkey zu hinterlegen" muss immer möglich sein).
 *
 * WebAuthn wird per CDP-Virtual-Authenticator getestet (Playwright 1.59 hat noch
 * kein hives `context.credentials`-API):
 *   - WebAuthn.addVirtualAuthenticator (ctap2, transport "internal" = passkey)
 *   - WebAuthn.setResponseOverrideBits (isBogusSignature → Signaturprüfung,
 *     die Backend rejects)
 *   - WebAuthn.removeVirtualAuthenticator
 *
 * Strategie: Registrierung läuft über den echten UI-Flow in EINEM BrowserContext
 * (der Virtual Authenticator erzeugt das Credential, der Backend speichert den
 * public Key), danach Logout + Passkey-Login im selben Context — das Credential
 * bleibt im Browser, es ist kein Credential-Key-Zugriff über die DB nötig.
 *
 * Flow unter Coverage:
 *  A) Vollzyklus: Passkey registrieren → Logout → Passkey-Login → Erfolg
 *  B) Falsche Signatur (CD Override) → lokaler Fehlermeldung, kein Login
 *  C) Kein WebAuthn-Support im Browser → lokaler Fehlermeldung
 *  D) Email-less-Login (keine E-Mail eingegeben) → Account via Credential-ID
 *  E) Login ohne passendes Credential im Browser (anderes Gerät/Device) →
 *     Abget "abgeword"
 *
 * Rules (AGENTS.md): REAL clicks only (no force, no page.evaluate clicks),
 * explicit visibility assertions, Screenshot per step.
 *
 * Test User: sabi@bluewhale.de / clibanarius (UI is German, but for robustness
 * the assertions are bilingual de/en regexes)
 * App: http://localhost:8088
 */
import { test, expect, Page, BrowserContext, Locator } from '@playwright/test';

// ──────────────────────────────────────────────────────────────
// Constants: test data + bilingual labels (de/en)
// ──────────────────────────────────────────────────────────────
const TEST_USER = 'sabi@bluewhale.de';
const TEST_PASSWORD = 'clibanarius';

/** UI language is per user (not browser locale) → bilingual assertions. */
const RE = {
  statusNone: /Kein Passkey hinterlegt\.|No passkey registered\./,
  statusRegistered: /Passkey hinterlegt\.|Passkey registered\./,
  busy: /Bitte warten…|Please wait…/,
  verificationFailed: /Passkey-Prüfung fehlgeschlagen|Passkey verification failed/,
  notRegistered: /kein Passkey hinterlegt|No passkey is registered/i,
  noSupport: /unterstützt keine Passkeys|does not support passkeys/i,
  cancelled: /abgebrochen|cancelled/i,
};

// ──────────────────────────────────────────────────────────────
// Helpers: password login / logout (same pattern as other specs)
// ──────────────────────────────────────────────────────────────

async function login(page: Page, username = TEST_USER, password = TEST_PASSWORD) {
  await page.goto('/login.xhtml');
  await page.locator('#username').fill(username);
  await page.locator('#password').fill(password);
  await page.locator('button[type="submit"]').click();
  await page.waitForURL(/userportal\.xhtml/, { timeout: 15_000 });
}

async function logout(page: Page) {
  const menuButton = page.locator('.ui-menubutton button').first();
  await expect(menuButton).toBeVisible({ timeout: 8_000 });
  await menuButton.click();
  const logoutItem = page.locator('.ui-menuitem a').filter({ hasText: 'Logout' });
  await expect(logoutItem).toBeVisible({ timeout: 8_000 });
  await logoutItem.click();
  await page.waitForURL(/logout\.xhtml/, { timeout: 15_000 });
}

/** Navigates to the profile page and waits for the passkey status to settle. */
async function gotoProfile(page: Page) {
  await page.goto('/secured/userProfile.xhtml', { waitUntil: 'networkidle' });
}

/**
 * Clicks a button whose handler calls window.confirm() and accepts the dialog.
 * The listener MUST be attached before the click: Playwright blocks locator.click()
 * until a triggered dialog is handled, so waiting for the dialog event afterwards
 * deadlocks (observed: test timeout at the click, no dialog event). Returns the
 * dialog message so callers can assert on it.
 */
async function clickAcceptingConfirm(page: Page, button: Locator): Promise<string> {
  let message = '';
  const handler = (dialog: import('@playwright/test').Dialog) => {
    message = dialog.message();
    void dialog.accept();
  };
  page.once('dialog', handler);
  try {
    await button.click();
  } finally {
    page.off('dialog', handler);
  }
  return message;
}

/**
 * Idempotent start state: Password login, remove an existing passkey (if any),
 * verify that the profile shows "No passkey".
 */
async function ensureNoPasskey(page: Page) {
  await login(page);
  await gotoProfile(page);

  const removeButton = page.locator('#passkeyRemoveButton');
  const addButton = page.locator('#passkeyAddButton');

  if (await removeButton.isVisible().catch(() => false)) {
    const dialogMessage = await clickAcceptingConfirm(page, removeButton);
    expect(dialogMessage).toMatch(/Passkey/i);
    await expect(page.locator('#passkeyStatusText'))
      .toContainText(RE.statusNone, { timeout: 15_000 });
  }

  await expect(page.locator('#passkeyStatusText')).toContainText(RE.statusNone, { timeout: 15_000 });
  await expect(addButton).toBeVisible();
}

/** Registers a passkey via the profile UI (virtual authenticator signs the attestation). */
async function registerPasskeyViaProfile(page: Page) {
  await gotoProfile(page);
  const addButton = page.locator('#passkeyAddButton');
  await expect(addButton).toBeVisible({ timeout: 15_000 });
  await addButton.click();

  const status = page.locator('#passkeyStatusText');
  await expect(status).toContainText(RE.statusRegistered, { timeout: 20_000 });
  await expect(page.locator('#passkeyRemoveButton')).toBeVisible();
}

/** Removes the registered passkey via the profile UI (accepts the confirm dialog). */
async function removePasskeyViaProfile(page: Page) {
  await gotoProfile(page);
  const removeButton = page.locator('#passkeyRemoveButton');
  await expect(removeButton).toBeVisible({ timeout: 15_000 });

  const dialogMessage = await clickAcceptingConfirm(page, removeButton);
  expect(dialogMessage).toMatch(/Passkey/i);

  const status = page.locator('#passkeyStatusText');
  await expect(status).toContainText(RE.statusNone, { timeout: 15_000 });
  await expect(page.locator('#passkeyAddButton')).toBeVisible();
}

// ──────────────────────────────────────────────────────────────
// CDP WebAuthn helper (Playwright 1.59: no high-level credentials API)
// ──────────────────────────────────────────────────────────────

interface VirtualAuthenticator {
  id: string;
  cdp: Awaited<ReturnType<BrowserContext['newCDPSession']>>;

  /** Zero out the signature in the authenticator response (backend must reject). */
  enableBogusSignature(): Promise<void>;
  /** Reset override bits to default (no override). */
  resetOverrideBits(): Promise<void>;
  dispose(): Promise<void>;
}

async function createVirtualAuthenticator(
  context: BrowserContext,
  page: Page,
): Promise<VirtualAuthenticator> {
  const cdp = await context.newCDPSession(page);
  await cdp.send('WebAuthn.enable');

  const { authenticatorId } = await cdp.send('WebAuthn.addVirtualAuthenticator', {
    options: {
      protocol: 'ctap2',
      ctap2Version: 'ctap2_1',
      transport: 'internal', // "passkey" transport — resident credential, auto selection
      hasResidentKey: true,
      isUserVerified: true, // UV bit succeeds without interaction (headless)
    },
  });

  return {
    id: authenticatorId,
    cdp,
    async enableBogusSignature() {
      await cdp.send('WebAuthn.setResponseOverrideBits', {
        authenticatorId,
        isBogusSignature: true,
      });
    },
    async resetOverrideBits() {
      await cdp.send('WebAuthn.setResponseOverrideBits', { authenticatorId });
    },
    async dispose() {
      try {
        await cdp.send('WebAuthn.removeVirtualAuthenticator', { authenticatorId });
      } catch {
        // already gone or context closed — not a failure for the test
      }
    },
  };
}

// ──────────────────────────────────────────────────────────────
// Tests
// ──────────────────────────────────────────────────────────────

test.describe('Passkey (WebAuthn)', () => {
  test.use({ viewport: { width: 1280, height: 900 } });

  test('A: Vollzyklus — Passkey registrieren, damit anmelden, wieder entfernen', async ({
    page,
    context,
  }) => {
    const auth = await createVirtualAuthenticator(context, page);

    try {
      // Start state: no passkey (idempotent after an interrupted run)
      await ensureNoPasskey(page);
      await page.screenshot({ path: '/tmp/passkey_a_no_passkey.png' });

      // Register via profile UI — the virtual authenticator creates + signs the credential
      await registerPasskeyViaProfile(page);
      await page.screenshot({ path: '/tmp/passkey_a_registered.png' });

      // Logout → fresh login attempt via the passkey button
      await logout(page);
      await page.goto('/login.xhtml');
      await page.locator('#username').fill(TEST_USER);

      const passkeyButton = page.locator('#passkeyLoginButton');
      await expect(passkeyButton).toBeVisible();
      await passkeyButton.click();

      // Passkey login completes the session → redirect to user portal
      await page.waitForURL(/userportal\.xhtml/, { timeout: 20_000 });
      await page.waitForLoadState('networkidle');
      await page.screenshot({ path: '/tmp/passkey_a_login_success.png' });

      // "Keinen Passkey" muss jederzeit möglich sein → entfernen
      await gotoProfile(page);
      const removeButton = page.locator('#passkeyRemoveButton');
      await expect(removeButton).toBeVisible();

      const dialogMessage = await clickAcceptingConfirm(page, removeButton);
      expect(dialogMessage).toMatch(/Passkey/i);

      const status = page.locator('#passkeyStatusText');
      await expect(status).toContainText(RE.statusNone, { timeout: 15_000 });
      await expect(page.locator('#passkeyAddButton')).toBeVisible();
      await page.screenshot({ path: '/tmp/passkey_a_removed.png' });
    } finally {
      await auth.dispose();
    }
  });

  test('B: Falsche Signatur (CD Override) → Fehlermeldung, kein Login', async ({
    page,
    context,
  }) => {
    const auth = await createVirtualAuthenticator(context, page);

    try {
      // Setup: registered passkey
      await ensureNoPasskey(page);
      await registerPasskeyViaProfile(page);
      await logout(page);

      // Corrupt the authenticator response → backend must reject the assertion
      await auth.enableBogusSignature();

      await page.goto('/login.xhtml');
      await page.locator('#username').fill(TEST_USER);

      const passkeyButton = page.locator('#passkeyLoginButton');
      await expect(passkeyButton).toBeVisible();
      await passkeyButton.click();

      // Localized verification error, still on the login page (no redirect)
      const status = page.locator('#passkeyLoginStatus');
      await expect(status).toBeVisible({ timeout: 20_000 });
      await expect(status).toContainText(RE.verificationFailed, { timeout: 10_000 });
      await expect(page).not.toHaveURL(/userportal\.xhtml/);
      await page.screenshot({ path: '/tmp/passkey_b_bad_signature.png' });

      // Reset + cleanup: backend must not keep the passkey for the next run
      await auth.resetOverrideBits();

      await login(page);
      await removePasskeyViaProfile(page);
    } finally {
      await auth.dispose();
    }
  });

  test('C: Kein WebAuthn-Support im Browser → Fehlermeldung', async ({ page, context }) => {
    // Strip the WebAuthn API before any page script runs
    await context.addInitScript(() => {
      try {
        Object.defineProperty(window, 'PublicKeyCredential', {
          configurable: true,
          writable: true,
          value: undefined,
        });
      } catch {
        // ignore — the visibility check below is the real assertion
      }
    });

    await page.goto('/login.xhtml');
    await page.locator('#username').fill(TEST_USER);

    const passkeyButton = page.locator('#passkeyLoginButton');
    await expect(passkeyButton).toBeVisible();
    await passkeyButton.click();

    const status = page.locator('#passkeyLoginStatus');
    await expect(status).toBeVisible({ timeout: 10_000 });
    await expect(status).toContainText(RE.noSupport, { timeout: 10_000 });
    await page.screenshot({ path: '/tmp/passkey_c_no_support.png' });
  });

  test('D: Email-less-Login (keine E-Mail eingegeben) → Account via Credential-ID', async ({
    page,
    context,
  }) => {
    // Registered passkey on the virtual authenticator (resident credential): the platform
    // prompt selects it automatically and the backend resolves the account from the
    // returned credentialId — no email is entered anywhere.
    const auth = await createVirtualAuthenticator(context, page);

    try {
      // Setup: registered passkey (idempotent start state)
      await ensureNoPasskey(page);
      await registerPasskeyViaProfile(page);
      await logout(page);

      await page.goto('/login.xhtml');
      // Intentionally no username/email entered — that is the point of this test.
      const passkeyButton = page.locator('#passkeyLoginButton');
      await expect(passkeyButton).toBeVisible();
      await passkeyButton.click();

      // Email-less passkey login completes the session → redirect to user portal
      await page.waitForURL(/userportal\.xhtml/, { timeout: 20_000 });
      await page.waitForLoadState('networkidle');
      await page.screenshot({ path: '/tmp/passkey_d_emailless_login.png' });

      // Cleanup for the next run
      await gotoProfile(page);
      const removeButton = page.locator('#passkeyRemoveButton');
      await expect(removeButton).toBeVisible();
      const dialogMessage = await clickAcceptingConfirm(page, removeButton);
      expect(dialogMessage).toMatch(/Passkey/i);
    } finally {
      await auth.dispose();
    }
  });

  test('E: Login ohne Credential im Browser → Abbruch-Hinweis', async ({
    page,
    context,
    browser,
  }) => {
    // Setup in the main context: registered passkey (virtual authenticator holds the credential)
    const auth = await createVirtualAuthenticator(context, page);

    try {
      await ensureNoPasskey(page);
      await registerPasskeyViaProfile(page);
      await logout(page);

      // Second context WITHOUT the registered credential → like signing in from a
      // different device: backend knows the passkey, browser has no matching credential.
      // NOTE: needs a virtual authenticator that holds NO credential — headless Chromium
      // hangs forever in get() when there is no authenticator at all (probe-verified),
      // while an empty authenticator rejects with NotAllowedError in ~70 ms.
      const otherContext = await browser.newContext();
      const otherPage = await otherContext.newPage();
      const otherAuth = await createVirtualAuthenticator(otherContext, otherPage);

      try {
        await otherPage.goto('/login.xhtml');
        await otherPage.locator('#username').fill(TEST_USER);

        const passkeyButton = otherPage.locator('#passkeyLoginButton');
        await expect(passkeyButton).toBeVisible();
        await passkeyButton.click();

        // get() rejects (NotAllowedError, no matching credential) → UI maps it to the
        // localized "cancelled" text
        const status = otherPage.locator('#passkeyLoginStatus');
        await expect(status).toBeVisible({ timeout: 20_000 });
        await expect(status).toContainText(RE.cancelled, { timeout: 10_000 });
        await otherPage.screenshot({ path: '/tmp/passkey_e_no_credential_in_browser.png' });
      } finally {
        await otherAuth.dispose();
        await otherContext.close();
      }

      // Cleanup: remove the passkey for the next run
      await login(page);
      await removePasskeyViaProfile(page);
    } finally {
      await auth.dispose();
    }
  });

});
