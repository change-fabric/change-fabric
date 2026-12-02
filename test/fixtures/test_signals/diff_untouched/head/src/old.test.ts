import { it, expect } from 'vitest';

it.only('old focused', () => {
  expect(1 + 1).toBe(2);
});

it.skip('old skipped', () => {
  expect(2 + 2).toBe(4);
});

it('plain', () => {
  expect(3 + 3).toBe(6);
  expect(4 + 4).toBe(8);
});
