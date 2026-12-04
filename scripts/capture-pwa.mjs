// Captures reference screenshots of the NotMuch Rust PWA with the shared UI fixtures.
//
// usage: node scripts/capture-pwa.mjs <NotMuchRustGui/web dir> <base URL> <output dir>
//
// The PWA dev server must already serve <base URL> (see scripts/compare-screens.sh).
// Every /api/v1 request is answered from UITests/Fixtures/mail.json; nothing reaches
// a real server or mailbox.
import { createRequire } from 'node:module';
import { mkdirSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const [webDir, baseURL, outDir] = process.argv.slice(2);
if (!webDir || !baseURL || !outDir) {
  console.error('usage: capture-pwa.mjs <web dir> <base URL> <output dir>');
  process.exit(2);
}
const require = createRequire(join(resolve(webDir), 'package.json'));
const { chromium, devices } = require('@playwright/test');
const here = dirname(fileURLToPath(import.meta.url));
const fixtures = JSON.parse(readFileSync(join(here, '..', 'UITests', 'Fixtures', 'mail.json'), 'utf8'));
mkdirSync(outDir, { recursive: true });

function lookup(method, path) {
  const parts = path.split('/').filter(Boolean);
  for (const [key, value] of Object.entries(fixtures.routes)) {
    const [verb, pattern] = key.split(' ');
    const expected = pattern.split('/').filter(Boolean);
    if (verb === method && expected.length === parts.length
        && expected.every((segment, index) => segment === '*' || segment === parts[index])) return value;
  }
  return null;
}

const browser = await chromium.launch({ executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH });
const missing = new Set();
for (const theme of ['light', 'dark']) {
  // Installed (home-screen) PWA: the full 390×844 iPhone screen, without browser bars.
  const context = await browser.newContext({
    ...devices['iPhone 13'], viewport: { width: 390, height: 844 }, baseURL, colorScheme: theme,
  });
  const page = await context.newPage();
  await page.addInitScript((theme) => {
    localStorage.setItem('notmuch-theme', theme);
    window.EventSource = class { addEventListener() {} close() {} };
  }, theme);
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const entry = lookup(route.request().method(), path);
    const headers = { 'X-Db-Revision': fixtures.revision, ...(entry?.headers ?? {}) };
    if (!entry) missing.add(`${route.request().method()} ${path}`);
    if (entry?.html) return route.fulfill({ body: entry.html, contentType: 'text/html', headers });
    return route.fulfill({ json: entry?.json ?? {}, headers });
  });
  const settle = async () => {
    await page.evaluate(() => document.fonts.ready);
    await page.waitForFunction(() => document.getAnimations().every((a) => a.playState !== 'running'));
    await page.waitForTimeout(300);
  };
  const capture = async (name) => {
    await settle();
    await page.screenshot({ path: join(outDir, `${theme}-${name}.png`) });
  };
  const step = async (name, action) => {
    try { await action(); } catch (error) { console.warn(`${theme} ${name}: ${error.message.split('\n')[0]}`); }
  };

  await page.goto('/');
  await page.locator('.mail-row').first().waitFor();
  await capture('inbox');
  await step('mailboxes', async () => {
    await page.getByLabel('Open accounts and mailboxes').click();
    await capture('mailboxes');
    await page.getByLabel('Close navigation').click();
  });
  await step('reader', async () => {
    await page.locator('.mail-row').first().click();
    await page.getByText('Thanks! I prefer the second option.').first().waitFor({ timeout: 5000 }).catch(() => {});
    await capture('reader');
  });
  await step('labels', async () => {
    await page.getByLabel('Edit conversation labels').click();
    await capture('labels');
    await page.getByRole('dialog').getByRole('button', { name: 'Cancel', exact: true }).click();
    await page.getByLabel(/^Back to/).click();
  });
  await step('compose', async () => {
    await page.locator('.compose-fab').click();
    await page.getByLabel('Message body').waitFor();
    await capture('compose');
    await page.getByLabel('Close composer').click();
  });
  await step('outbox', async () => {
    await page.getByRole('navigation').getByRole('button', { name: 'Outbox' }).click();
    await capture('outbox');
  });
  await step('settings', async () => {
    await page.getByRole('navigation').getByRole('button', { name: 'Settings' }).click();
    await capture('settings');
  });
  // Milestone 2 screens. Each starts from a fresh load so one failed step cannot leave a sheet open.
  const fresh = async () => {
    await page.goto('/');
    // The app restores the last view on reload, so return to the mailbox explicitly.
    const mail = page.getByRole('navigation').getByRole('button', { name: 'Mail', exact: true });
    if (await mail.isVisible()) await mail.click();
    await page.locator('.mail-row').first().waitFor({ timeout: 8000 });
  };
  const openReader = async () => {
    await fresh();
    await page.locator('.mail-row').first().click();
    await page.getByText('Thanks! I prefer the second option.').first().waitFor({ timeout: 5000 });
  };
  const openSettings = async (row) => {
    await fresh();
    await page.getByRole('navigation').getByRole('button', { name: 'Settings' }).click();
    await page.locator('.settings-row', { hasText: row }).first().click();
  };
  await step('details', async () => {
    await openReader();
    await page.getByLabel('Message actions').first().click();
    await page.getByRole('button', { name: 'Message details' }).click();
    await page.getByText('sketches.pdf').first().waitFor({ timeout: 5000 });
    await capture('details');
  });
  await step('move', async () => {
    await openReader();
    await page.getByLabel('More actions').click();
    await page.getByRole('button', { name: 'Move to folder' }).click();
    await page.locator('.copy-row input[type=checkbox]').first().check();
    await page.locator('#move-destination').selectOption({ label: 'Personal / Projects' });
    await capture('move');
  });
  await step('labelManager', async () => {
    await openSettings('Labels');
    await capture('labelManager');
  });
  await step('smartFolders', async () => {
    await openSettings('Smart folders');
    await capture('smartFolders');
  });
  await step('contacts', async () => {
    await openSettings('Contacts');
    await page.getByRole('heading', { name: 'Contacts' }).waitFor({ timeout: 5000 });
    await capture('contacts');
  });
  await step('accounts', async () => {
    await openSettings('Accounts and sending identities');
    await page.getByRole('heading', { name: 'Accounts' }).waitFor({ timeout: 5000 });
    await capture('accounts');
  });
  await context.close();
}
await browser.close();
if (missing.size) console.log(`Routes without fixtures (answered {}): ${[...missing].sort().join(', ')}`);
