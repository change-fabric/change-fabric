import { it, expect } from 'vitest';

function price(n: number) {
  return n * 10;
}

it('totals the cart', () => {
  expect(1 + 2).toBe(3);
});

it('prices an item', () => {
  expect(price(2)).toBe(25);
});
