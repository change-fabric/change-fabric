import { it, expect } from 'vitest';
it.only('present marker', () => { expect(1 + 1).toBe(2); });
it.skip('present skip', () => { expect(2 + 2).toBe(4); });
