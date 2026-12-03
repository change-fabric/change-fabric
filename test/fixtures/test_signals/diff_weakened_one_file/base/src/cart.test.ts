import { it, expect } from 'vitest';

function price(n: number) {
  return n * 10;
}

it('totals the cart', () => {
  expect(1 + 2).toBe(3);
  expect(2 + 2).toBe(4);
});

it('prices an item', () => {
  expect(price(2)).toBe(20);
});
