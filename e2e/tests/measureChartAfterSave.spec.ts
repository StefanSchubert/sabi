/*
 * <!--
 *   - Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 *   - See project LICENSE file for the detailed terms and conditions.
 *   -->
 *
 */

/**
 * E2E-Test: Trend-Chart nach Einheit-Auswahl / Messwert-Speichern (UAT 2026-12-22, Item C)
 *
 * Bug: Der Chart-Panel hatte rendered="#{recentChartJson != null}" — bei initialem Render
 * (keine Einheit gewählt) existierte die DOM-NODE gar nicht. JSF/PrimeFaces <update> kann
 * nur EXISTIERENDE Nodes ersetzen, nie neue erzeugen → spätere AJAX-Updates (Einheit wählen,
 * speichern) waren stille No-Ops und das Chart erschien nie.
 * Fix: Wrapper h:panelGroup "recentChartArea" (immer gerendert) als Update-Ziel.
 *
 * Rules (AGENTS.md): REAL clicks only, explicit visibility assertions, no force/evaluate-clicks.
 * Testuser: sabi@bluewhale.de / clibanarius (Tanks: Nano-Reef id=1, Freshwater id=2)
 * App: http://localhost:8088
 */
import { test, expect, Page } from '@playwright/test';

async function login(page: Page) {
  await page.goto('/login.xhtml');
  await page.locator('#username').fill('sabi@bluewhale.de');
  await page.locator('#password').fill('clibanarius');
  await page.locator('button[type="submit"]').click();
  await page.waitForLoadState('networkidle');
}

function waitForMeasureAjax(page: Page) {
  return page.waitForResponse(
    (resp) => resp.request().method() === 'POST' && resp.url().includes('measureView.xhtml'),
    { timeout: 20_000 }
  );
}

/** Liest die Chart.js-Daten (Labels + Werte des Messwert-Datasets) über die Chart-Instanz-Registry. */
function readChartData(page: Page): Promise<{ labels: string[]; values: number[] } | null> {
  return page.evaluate(() => {
    const panel = document.getElementById('measureform:recentChart');
    const canvas = panel ? (panel.querySelector('canvas') as HTMLCanvasElement | null) : null;
    const Chart = (window as any).Chart;
    if (!canvas || !Chart) return null;
    const inst = Chart.getChart(canvas);
    if (!inst) return null;
    const labels: string[] = inst.data?.labels ?? [];
    const ds = (inst.data?.datasets ?? [])[0];
    return { labels, values: ds ? (ds.data as number[]) : [] };
  });
}

test.describe('Measurement Chart After Save (UAT Item C)', () => {

  test.use({ viewport: { width: 1280, height: 1400 } });

  test('KH-Einheit wählen zeigt Chart; nach Save erscheint der neue Messwert im Chart', async ({ page }) => {
    await login(page);
    await page.goto('/secured/measureView.xhtml', { waitUntil: 'networkidle' });
    await expect(page.locator('#measureform')).toBeAttached({ timeout: 10_000 });

    // Persistent wrapper muss ab dem ERSTEN Render im DOM sein (Fix für das Node-creation-Noop)
    const wrapper = page.locator('#measureform\\:recentChartArea');
    await expect(wrapper).toBeAttached();

    // Tank: frische Session → Nano-Reef ist deterministischer Fallback (keine Aktion nötig)
    const tankMenu = page.locator('#measureform .ui-selectonemenu:has(select[id$=":tankselection_input"])').first();
    await expect(tankMenu.locator('.ui-selectonemenu-label')).toContainText('Nano-Reef', { timeout: 8_000 });

    // --- KH-Einheit auswählen → Chart muss SOFORT erscheinen (war der Report-Bug) ---
    const unitMenu = page.locator('#measureform .ui-selectonemenu:has(select[id$=":unitselection_input"])').first();
    const unitLabel = unitMenu.locator('.ui-selectonemenu-label');
    await expect(unitLabel).toBeVisible({ timeout: 8_000 });

    await unitLabel.click();
    const panel = page.locator('[id$=":unitselection_panel"]');
    await expect(panel).toBeVisible({ timeout: 8_000 });
    const khItem = panel.locator('li.ui-selectonemenu-item', { hasText: /KH/i }).first();
    await Promise.all([waitForMeasureAjax(page), khItem.click()]);
    await page.waitForLoadState('networkidle');

    const chartPanel = page.locator('#measureform\\:recentChart');
    await expect(chartPanel).toBeVisible({ timeout: 10_000 });
    await expect(page.locator('#measureform\\:recentChart canvas')).toBeAttached({ timeout: 10_000 });
    const dataAfterUnitSelect = await readChartData(page);
    expect(dataAfterUnitSelect, 'Chart-Daten nach Einheit-Auswahl fehlen').not.toBeNull();

    // --- Neuen KH-Messwert speichern → Chart muss sich aktualisieren (inkl. neuem Punkt) ---
    // Pflichtfeld "Datum" setzen: p:datePicker rendert readonlyInput=true, daher wird das
    // Attribute vor dem fill entfernt (Test-Setup; das eigentliche Save-Click ist ein echter Click).
    // Format dd.MM.yyyy (Pattern + de-Locale im XHTML).
    const dateInput = page.locator('#measureform\\:measureDate_input');
    await expect(dateInput).toBeVisible({ timeout: 8_000 });
    await page.evaluate(() => {
      const el = document.getElementById('measureform:measureDate_input') as HTMLInputElement | null;
      if (el) el.removeAttribute('readonly');
    });
    const todayStr = new Date().toLocaleDateString('de-DE', { day: '2-digit', month: '2-digit', year: 'numeric' });
    await dateInput.fill(todayStr);

    const newValue = Number((1 + Math.random() * 0.5).toFixed(2)); // plausibler KH-Wert (1.00–1.50)
    // UI-Locale de → Dezimaltrennzeichen ist das Komma (f:convertNumber)
    await page.locator('#measureform\\:measuredValue').fill(newValue.toFixed(2).replace('.', ','));

    const [saveResp] = await Promise.all([
      waitForMeasureAjax(page),
      page.locator('#measureform\\:saveAction').click(),
    ]);
    expect(saveResp.ok()).toBeTruthy();

    // Kein Fehler aus dem Backend
    await expect(page.locator('.ui-messages-error')).toHaveCount(0, { timeout: 8_000 });
    await expect(page.locator('#measureform\\:chartEmptyMsg')).toHaveCount(0);

    // Chart bleibt sichtbar und der NEUE Messwert ist der letzte Datenpunkt
    await expect(chartPanel).toBeVisible({ timeout: 10_000 });
    const dataAfterSave = await readChartData(page);
    expect(dataAfterSave, 'Chart-Daten nach Save fehlen').not.toBeNull();

    const lastValue = dataAfterSave.values[dataAfterSave.values.length - 1];
    expect(Math.abs(lastValue - newValue), `letzter Punkt ${lastValue} != neu gespeichert ${newValue}`)
        .toBeLessThan(0.01);

    await page.screenshot({ path: '/tmp/chart-after-save.png', fullPage: true });
  });
});
