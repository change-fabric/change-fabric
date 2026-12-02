import { test, expect } from '@jest/globals';

test('jest imported expect', () => {
  expect([1, 2].length).toBe(2);
});
