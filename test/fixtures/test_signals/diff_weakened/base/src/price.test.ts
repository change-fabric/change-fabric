import { it, expect } from 'vitest';

function price(n: number) {
  return n * 10;
}

it('prices an item', () => {
  expect(price(2)).toBe(20);
});

it('names an item', () => {
  expect(String(price(1))).toBe('10');
});
