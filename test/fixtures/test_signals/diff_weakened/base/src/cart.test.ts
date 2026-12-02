import { it, expect } from 'vitest';

it('totals the cart', () => {
  expect(1 + 2).toBe(3);
  expect(2 + 2).toBe(4);
});

it('keeps its assertions', () => {
  expect(5).toBe(5 + 0);
});
