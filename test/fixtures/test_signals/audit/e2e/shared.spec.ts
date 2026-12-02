import { test, expect } from './fixtures';

test('expect re-exported from the fixtures file', async ({ page }) => {
  await expect(page.getByRole('button')).toBeEnabled();
});
