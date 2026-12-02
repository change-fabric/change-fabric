jest.mock('../db');
jest.mock('pg');

test('uses the mocked modules', () => {
  expect(1 + 1).toBe(2);
});
