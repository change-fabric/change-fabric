import { test, expect } from '@playwright/test';

test('playwright expect on a page', async ({ page }) => {
  await page.goto('/login');
  await expect(page).toHaveTitle(/Login/);
});

test('playwright expect on a locator', async ({ page }) => {
  await expect(page.locator('h1')).toBeVisible();
});

test('playwright with no expect is unknown', async ({ page }) => {
  await page.goto('/login');
});
