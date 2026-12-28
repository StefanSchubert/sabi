import { expect, test } from '@playwright/test';

test('slow passkey request shows feedback and recovers on network failure', async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await page.setViewportSize({ width: 375, height: 667 });
    await page.goto('/login.xhtml');
    const status = page.locator('#request-status');
    await expect(status).toHaveCount(1);
    await expect(status).toBeEmpty();

    let release!: () => void;
    const pending = new Promise<void>(resolve => { release = resolve; });
    await page.route('**/webclient/passkey/login/options', async route => {
        await pending;
        await route.abort();
    });

    const button = page.locator('#passkeyLoginButton');
    await expect(button).toBeVisible();
    await button.click();
    try {
        await expect(status).toBeInViewport();
        const message = await status.getAttribute('data-message');
        expect(message).toBeTruthy();
        await expect(status).toHaveText(message!);
        await expect(status).toHaveCSS('pointer-events', 'none');
        expect(await status.evaluate(el => getComputedStyle(el, '::before').animationName)).toBe('none');
    } finally {
        release();
    }
    await expect(status).toBeEmpty();
    await expect(button).toBeEnabled();
});

test('a failed PrimeFaces POST clears the status', async ({ page }) => {
    await page.goto('/login.xhtml');
    const status = page.locator('#request-status');
    const request = page.waitForRequest(req => req.method() === 'POST');
    let release!: () => void;
    const pending = new Promise<void>(resolve => { release = resolve; });
    await page.route('**/login.xhtml*', async route => {
        await pending;
        await route.fulfill({ status: 500, body: 'Test error' });
    });
    await page.evaluate(() => {
        (window as any).PrimeFaces.ab({ s: 'welcome', f: 'welcome-form', p: 'welcome' });
    });
    try {
        await request;
        await expect(status).toBeVisible();
    } finally {
        release();
    }
    await expect(status).toBeEmpty();
});

test('a form submission with no replacement document eventually clears', async ({ page }) => {
    await page.goto('/login.xhtml');
    test.skip(!await page.evaluate(() => 'navigation' in window), 'Requires the Navigation API');
    await page.clock.install();
    await page.route('**/login.xhtml*', route => route.fulfill({ status: 204 }));
    const login = page.getByRole('button', { name: 'Login', exact: true });
    await expect(login).toBeVisible();
    const response = page.waitForResponse(res => res.status() === 204);
    await login.click({ noWaitAfter: true });
    await response;
    await page.clock.fastForward(500);
    await expect(page.locator('#request-status')).toBeVisible();
    await page.clock.fastForward(30000);
    await expect(page.locator('#request-status')).toBeEmpty();
});

test('quick and overlapping PrimeFaces requests share one delayed status', async ({ page }) => {
    await page.goto('/pwreset.xhtml');
    const status = page.locator('#request-status');
    await expect(status).toHaveCount(1);
    await page.clock.install();
    const send = () => page.evaluate(() => {
        (window as any).jQuery(document).trigger('pfAjaxSend');
    });
    const complete = () => page.evaluate(() => {
        (window as any).jQuery(document).trigger('pfAjaxComplete');
    });

    await send();
    await complete();
    await page.clock.fastForward(500);
    await expect(status).toBeEmpty();

    await send();
    await send();
    await page.clock.fastForward(500);
    await expect(status).toBeVisible();
    await complete();
    await expect(status).toBeVisible();
    await complete();
    await expect(status).toBeEmpty();
});
